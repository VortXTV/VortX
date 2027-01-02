// Synthetic values and controlled completions only. The runner extracts the production renderer state.
import Foundation

// Only synthetic completions. The production model still selects, requests and decodes the response.
@MainActor final class URLSession {
    static let shared = URLSession()
    var response: Gate?
    var hosts: [String] = []
    var identity = ""
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let response, let url = request.url, let host = url.host else { preconditionFailure("unexpected request") }
        precondition(request.cachePolicy == .reloadIgnoringLocalCacheData)
        hosts.append(host)
        // Two overlapping readers must never overwrite the gate's pending continuation.
        guard response.continuation == nil else { throw URLError(.resourceUnavailable) }
        let art = await response.wait()!
        let body = Data("{\"meta\":{\(identity)\"background\":\"\(art)\",\"description\":\"\(art)\"}}".utf8)
        return (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

@MainActor final class LiveStationPrivacy {
    static let shared = LiveStationPrivacy()
    var revision = UUID()
    static var membership: LiveStationPrivacy { shared }
    func withholds(_ id: String, from base: String) -> Bool { false }
    static func permitsArtwork(_ data: Data, id: String, type: String, endpoint: URL) async -> Bool { true }
}
struct ProfileAddonPreferences {
    var disabledAddonURLsOverride: [String]?
}
struct UserProfile {
    let id = UUID()
    var isKids = false
    var pin: String?
    var isOwner = false
    var usesOwnAccount = false
    var familyEdit = false
    var disabledAddons: [String]?
    var addonPreferences: ProfileAddonPreferences?
}
@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    var active: UserProfile? = UserProfile()
    var activeID: UUID? { active?.id }
    var needsPicker = false
    var main: UserProfile?
    var profiles: [UserProfile] { [active, main].compactMap { $0 } }
    var activeInheritsAddonVisibility: Bool { main != nil && active?.addonPreferences?.disabledAddonURLsOverride == nil }
    func isAddonDisabledForActive(base: String) -> Bool { active?.disabledAddons?.contains(base) == true }
}
@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    typealias NativeAcceptedNavigationTarget = UUID
    var grant: UUID? = UUID()
    var providers: [String] = []
    var manifests: [String: [String: Any]] = [:]
    func captureNativeEpisodeSourceRegistry() -> (data: Data, isCurrent: @MainActor () -> Bool)? {
        guard let grant else { return nil }
        let inventory: [[String: Any]] = providers.map {
            ["transportUrl": $0, "manifest": manifests[$0] ?? ["resources": ["meta"]]]
        }
        return (try! JSONSerialization.data(withJSONObject: inventory), { self.grant == grant })
    }
    func captureNativeAcceptedNavigationTarget() -> UUID? { grant }
    func nativeAcceptedNavigationTargetIsCurrent(_ expected: UUID) -> Bool { grant == expected }
}

@MainActor final class Gate {
    var continuation: CheckedContinuation<String?, Never>?
    func wait() async -> String? {
        await withCheckedContinuation { continuation = $0 }
    }
    func untilWaiting() async {
        let deadline = ContinuousClock.now + .seconds(3)
        while continuation == nil {
            precondition(ContinuousClock.now < deadline, "expected an image request")
            await Task.yield()
        }
    }
    func release(_ result: String?) { continuation!.resume(returning: result); continuation = nil }
}

extension FocusedItemModel {
    func settle() async { while pending != nil { try? await Task.sleep(for: .milliseconds(5)) } }
    var focusWork: DispatchWorkItem? { pending }
    var metadataCompletion: Task<Void, Never>? { pendingEnrichment }
    static func addresses(_ hero: FocusedHero, access: TVArtworkAccess) -> [String] {
        metaURLs(for: hero, access: access).compactMap(\.host)
    }
}

@main enum TVBackdropContinuityTests {
    @MainActor static func posterReturn() throws {
        let key = ["series", "shared"]
        let other = ["movie", "shared"]
        var shown = (0..<83).map { ["movie", String($0)] } + [key, other]
        var revision = UUID()
        var restore = TVPosterReturn<UUID>()
        func visible(_ route: UUID) -> Bool {
            route == revision && shown.filter { $0 == key }.count == 1
        }
        func choose() { restore.select(revision, key: key) }
        func begin() -> UUID {
            choose()
            precondition(restore.ticket(for: key) == nil, "opening detail must never move focus")
            precondition(restore.begin(visible) == key && restore.ticket(for: other) == nil)
            return restore.ticket(for: key)!
        }
        let returned = begin()
        shown += (100..<145).map { ["series", String($0)] }
        precondition(!restore.finish(returned, key: other, visible), "same id, different type")
        precondition(restore.finish(returned, key: key, visible), "page append keeps the requested poster")
        precondition(!restore.finish(returned, key: key, visible), "one selection restores once")
        let automatic = begin()
        restore.focusMoved(from: nil, to: other)
        precondition(restore.finish(automatic, key: key, visible), "automatic initial placement does not steal Back")
        let delayed = begin()
        let replacement = begin()
        precondition(!restore.finish(delayed, key: key, visible))
        precondition(restore.finish(replacement, key: key, visible))
        for move in [other, nil] {
            let ticket = begin()
            restore.focusMoved(from: key, to: move)
            precondition(!restore.finish(ticket, key: key, visible), "a new card or pill wins")
        }
        let remote = begin()
        restore.cancel()
        precondition(!restore.finish(remote, key: key, visible), "a remote move wins even if focus did not move")
        let removed = begin()
        shown.removeAll { $0 == key }
        precondition(!restore.finish(removed, key: key, visible))
        shown += [key]
        let transient = begin()
        shown.removeLast()
        restore.validate(visible)
        shown.append(key)
        precondition(!restore.finish(transient, key: key, visible), "a removed poster does not reclaim focus on reappearance")
        shown += [key]
        choose()
        precondition(restore.begin(visible) == nil, "ambiguous destination cannot scroll")
        shown.removeLast()
        let refreshed = begin()
        revision = UUID()
        precondition(!restore.finish(refreshed, key: key, visible), "same ids after catalogue or filter replacement")
        let reset = begin()
        TabScrollToTop.shared.bump("discover")
        precondition(!restore.finish(reset, key: key, visible), "explicit tab reset wins")
        let changedViewer = begin()
        CoreBridge.shared.grant = UUID()
        precondition(!restore.finish(changedViewer, key: key, visible), "reopened profile has a new grant")
        choose()
        ProfileStore.shared.needsPicker = true
        precondition(restore.begin(visible) == nil, "profile picker blocks the scroll")
        choose()
        ProfileStore.shared.needsPicker = false
        precondition(restore.begin(visible) == nil, "a locked gesture cannot be revived")
        let filtered = ["movie", "catalog", "Drama"]
        let old = ["movie", "catalog", "Comedy"]
        let shownFirst = shown[0]
        func enter(_ filter: [String]) -> [String]? {
            restore.beginFirst(revision, key: shownFirst, filter: filter) { $0 == revision }
        }
        restore.changedFilter(filtered)
        precondition(!restore.wantsFirst(cardFocused: true), "changing a chip alone must not steal focus")
        restore.remoteMove(down: true, failed: false)
        precondition(!restore.wantsFirst(cardFocused: false), "Down to another chip stays native")
        precondition(restore.wantsFirst(cardFocused: true))
        precondition(enter(old) == nil, "the previous grid must not consume Down")
        guard restore.wantsFirst(cardFocused: false) else {
            print("FAIL replacing the old focused card with a spinner dropped the requested Down")
            exit(1)
        }
        precondition(enter(filtered) == shownFirst, "use the first match even after the old grid lost focus")
        let entering = restore.ticket(for: shownFirst)!
        precondition(restore.finish(entering, key: shownFirst) { $0 == revision })
        precondition(enter(filtered) == nil)
        restore.changedFilter(filtered)
        restore.remoteMove(down: true, failed: true)
        precondition(restore.wantsFirst(cardFocused: false), "Down while loading waits for a visible result")
        restore.remoteMove(down: false, failed: false)
        precondition(enter(filtered) == nil, "a later direction cancels the queued move")
        restore.changedFilter(filtered)
        restore.remoteMove(down: true, failed: true)
        restore.changedFilter(old)
        precondition(enter(filtered) == nil && enter(old) == nil, "a new filter needs its own Down")
        restore.remoteMove(down: true, failed: true)
        CoreBridge.shared.grant = UUID()
        precondition(enter(old) == nil, "a new viewer cannot inherit the earlier Down")
        restore.changedFilter(old)
        restore.remoteMove(down: true, failed: true)
        TabScrollToTop.shared.bump("discover")
        precondition(enter(old) == nil, "explicit tab reset wins over a pending Down")
        print("PASS native chip traversal, delayed filtered entry, replacement, cancellation and viewer guards")
        let rows = Array(shown.prefix(6))
        for scrolled in [false, true] {
            for detail in [false, true] {
                for index in 0..<rows.count {
                    let handled = restore.handlesBack(scrolled: scrolled, detailOpen: detail,
                                                       focused: rows[index], firstRow: rows.prefix(3))
                    precondition(handled == (scrolled && !detail && index >= 3))
                }
            }
        }
        precondition(!restore.handlesBack(scrolled: true, detailOpen: false, focused: nil, firstRow: rows.prefix(3)))
        print("PASS only a deeper focused row intercepts Back, leaving first-row, controls and details alone")
        for name in ["DiscoverView", "BrowseGridView"] {
            let source = try String(contentsOfFile: "app/SourcesTV/\(name).swift", encoding: .utf8)
            precondition(source.contains("posterReturn.changedFilter(") && source.contains("posterReturn.beginFirst(")
                         && source.contains("posterReturn.remoteMove("), "both grids must receive native directional moves")
            precondition(source.contains("posterReturn.select(") && source.contains("posterReturn.begin(")
                            && source.contains(".whenPosterVisible(posterReturn.ticket(")
                            && source.contains(".onPosterRemoteMove") && source.contains("posterReturn.finish("),
                         "both grids must wait for the selected card and cancel on user movement")
        }
        print("PASS typed poster return, page growth, removal, duplicate, interrupted layout, tab reset and viewer change")
    }

    /// The backdrop title comes before Home's own wait, so a busy launch must not hold it back either.
    @MainActor static func busyPool() async {
        let pool = await BusyTaskPool()
        let model = FocusedItemModel()
        await pool.wait(for: { model.hero != nil }) {
            model.focus(FocusedHero(id: "busy", type: "movie", title: "busy", backdrop: "https://art.invalid/busy", metaLine: "", overview: "current"))
        }
        precondition(pool.isFull)
        precondition(model.hero?.id == "busy", "a full task pool cannot delay the focused title")
        pool.release()
        print("PASS the focused title shows on time while the shared task pool is full")
    }

    @MainActor static func sharedHeroRequests() async throws {
        let session = URLSession.shared
        defer { session.response = nil }
        func sparse(_ id: String, _ line: String = "Movie") -> FocusedHero {
            FocusedHero(id: id, type: "movie", title: id, backdrop: "seed", metaLine: line, overview: nil)
        }
        let requests = session.hosts.count
        let model = FocusedItemModel()
        model.seedIfEmpty(nil)
        let first = Gate()
        session.response = first
        model.warm([sparse("warm"), sparse("warm")])
        await first.untilWaiting()
        model.focus(sparse("warm", "Movie  ·  52% watched"))
        await model.settle()
        first.release("shared")
        await model.metadataCompletion?.value
        guard session.hosts.count == requests + 1, model.hero?.overview == "shared",
              model.hero?.metaLine.hasSuffix("52% watched") == true else {
            print("FAIL warm and focus must share one request and keep live progress")
            exit(1)
        }

        let seeded = FocusedItemModel()
        let second = Gate()
        session.response = second
        seeded.seedIfEmpty(sparse("seed-and-warm"))
        await second.untilWaiting()
        let metadata = seeded.metadataCompletion
        seeded.warm([sparse("seed-and-warm")])
        seeded.suspendArtwork()
        second.release("warm-only")
        await metadata?.value
        precondition(session.hosts.count == requests + 2 && seeded.hero?.overview == nil,
                     "a warm subscriber may keep a request alive but cannot resurrect retired focus")
        precondition(FocusedItemModel.cachedHero(for: "seed-and-warm")?.overview == "warm-only")

        let during = Gate()
        session.response = during
        model.warm([sparse("during-dwell")])
        await during.untilWaiting()
        model.focus(sparse("during-dwell"))
        during.release("arrived-during-dwell")
        await model.settle()
        precondition(session.hosts.count == requests + 3 && model.hero?.overview == "arrived-during-dwell",
                     "resolve the cache again after the focus debounce")

        let retired = Gate()
        session.response = retired
        let restart = FocusedItemModel()
        restart.seedIfEmpty(sparse("restart"))
        await retired.untilWaiting()
        let previous = restart.metadataCompletion
        restart.resetFocus()
        let fresh = Gate()
        session.response = fresh
        restart.seedIfEmpty(sparse("restart"))
        await fresh.untilWaiting()
        retired.release("stale")
        await previous?.value
        precondition(FocusedItemModel.cachedHero(for: "restart") == nil)
        fresh.release("replacement")
        await restart.metadataCompletion?.value
        precondition(session.hosts.count == requests + 5 && restart.hero?.overview == "replacement")
        seeded.resumeArtwork()
        precondition(seeded.hero?.overview == "warm-only" && session.hosts.count == requests + 5)
        let returning = FocusedItemModel()
        let active = Gate()
        session.response = active
        returning.seedIfEmpty(sparse("returning"))
        await active.untilWaiting()
        returning.warm([sparse("returning")])
        let outstanding = returning.metadataCompletion
        returning.suspendArtwork()
        returning.resumeArtwork()
        active.release("on-return")
        await outstanding?.value
        precondition(returning.hero?.overview == "on-return" && session.hosts.count == requests + 6,
                     "Back must rejoin an in-flight warm request and keep its current grant")
        print("PASS shared hero reads, progress, suspended focus, warm completion during dwell and owner reset")
    }

    @MainActor static func main() async throws {
        try posterReturn()
        let frame = TVBackdropFrame<String>()
        let grant = UUID()
        func request(_ id: String, owner: UUID = grant, pixels: Int = 1920) -> TVBackdropRequest {
            .init(candidates: ["https://art.invalid/\(id)"], maxPixel: pixels, focus: .init(grant: owner, id: UUID()))
        }
        let a = request("a"), b = request("b"), c = request("c")
        await frame.load(a, isCurrent: { true }) { _, size in
            precondition(size == 1920)
            return "A"
        }
        precondition(frame.display(for: a)?.dimmed == false)
        let pending = Gate()
        let old = Task { await frame.load(b, isCurrent: { true }) { _, _ in await pending.wait() } }
        await pending.untilWaiting()
        precondition(frame.display(for: b)?.image == "A" && frame.display(for: b)?.dimmed == true)
        precondition(frame.display(for: c)?.image == "A")
        precondition(frame.display(for: request("c", owner: UUID())) == nil)
        precondition(frame.display(for: .init(candidates: [], maxPixel: 1920, focus: c.focus)) == nil)
        precondition(frame.display(for: .init(candidates: c.candidates, maxPixel: 1920, focus: nil)) == nil)
        await frame.load(c, isCurrent: { true }) { _, _ in "C" }
        pending.release("late B")
        await old.value
        precondition(frame.display(for: c)?.image == "C" && frame.display(for: c)?.dimmed == false)
        let retry = Gate()
        let late = Task { await frame.load(a, isCurrent: { true }) { _, _ in await retry.wait() } }
        await retry.untilWaiting()
        await frame.load(a, isCurrent: { true }) { _, _ in "new A" }
        retry.release(nil)
        await late.value
        precondition(frame.display(for: a)?.image == "new A", "same-key late failure must not erase a newer result")
        await frame.load(b, isCurrent: { true }) { _, _ in nil }
        precondition(frame.display(for: b) == nil && frame.display(for: a) == nil)
        var calls = 0
        let detail = TVBackdropRequest(candidates: a.candidates + b.candidates, maxPixel: 3840, focus: nil)
        await frame.load(detail, isCurrent: { true }) { url, size in
            calls += 1
            precondition(size == 3840)
            return url == b.candidates[0] ? "detail fallback" : nil
        }
        precondition(calls == 2 && frame.display(for: detail)?.image == "detail fallback")
        precondition(frame.display(for: a) == nil)
        precondition(frame.display(for: .init(candidates: detail.candidates, maxPixel: 1920, focus: nil)) == nil)
        await frame.load(a, isCurrent: { true }) { _, _ in "A" }
        let cancelled = Gate()
        let loading = Task { await frame.load(b, isCurrent: { true }) { _, _ in await cancelled.wait() } }
        await cancelled.untilWaiting()
        loading.cancel()
        cancelled.release("B")
        await loading.value
        precondition(frame.display(for: c)?.image == "A", "task handoff keeps only the last accepted image")
        let departed = Gate()
        let leaving = Task { await frame.load(c, isCurrent: { true }) { _, _ in await departed.wait() } }
        await departed.untilWaiting()
        frame.retire()
        departed.release("late C")
        await leaving.value
        precondition(frame.display(for: c) == nil)
        await frame.load(a, isCurrent: { true }) { _, _ in "A" }
        var current = true
        await frame.load(b, isCurrent: { current }) { _, _ in current = false; return "B" }
        precondition(frame.display(for: b) == nil)
        await frame.load(c, isCurrent: { false }) { _, _ in preconditionFailure("revoked grant started an image") }
        await frame.load(.init(candidates: [], maxPixel: 1920, focus: c.focus), isCurrent: { true }) { _, _ in
            preconditionFailure("missing artwork started an image")
        }

        // The small copy of a 4K picture comes first and goes when the original is there.
        let large = request("large", pixels: 3840)
        var sizes: [Int] = []
        let arriving = Gate()
        let slow = Task {
            await frame.load(large, draft: "https://art.invalid/small", isCurrent: { true }) { url, size in
                sizes.append(size)
                return url.hasSuffix("small") ? "small" : await arriving.wait()
            }
        }
        await arriving.untilWaiting()
        precondition(sizes == [1280, 3840] && frame.display(for: large)?.image == "small"
                     && frame.display(for: large)?.dimmed == false)
        arriving.release("large")
        await slow.value
        precondition(frame.display(for: large)?.image == "large")
        sizes = []
        await frame.load(large, draft: "https://art.invalid/small", isCurrent: { true }) { _, size in
            sizes.append(size)
            return "again"
        }
        precondition(sizes == [3840], "a picture on the page needs no small copy")
        let offline = request("offline", pixels: 3840)
        await frame.load(offline, draft: "https://art.invalid/small", isCurrent: { true }) { url, _ in
            url.hasSuffix("small") ? "small" : nil
        }
        precondition(frame.display(for: offline)?.image == "small", "without the original its small copy stays")
        await frame.load(large, draft: "https://art.invalid/small", isCurrent: { true }) { _, _ in nil }
        precondition(frame.display(for: offline) == nil && frame.display(for: large) == nil,
                     "another title's picture never stays")
        var granted = true
        await frame.load(large, draft: "https://art.invalid/small", isCurrent: { granted }) { url, _ in
            precondition(url.hasSuffix("small"), "a revoked grant starts no second request")
            granted = false
            return "small"
        }
        precondition(frame.display(for: large) == nil)

        let model = FocusedItemModel()
        func hero(_ id: String) -> FocusedHero {
            FocusedHero(id: id, type: "movie", title: id, backdrop: "https://art.invalid/\(id)", metaLine: "", overview: "current")
        }
        let oldHero = FocusedHero(id: "same", type: "movie", title: "prior", backdrop: "https://old.invalid/hero",
                              metaLine: "★ 8.4", overview: "prior", logo: "https://old.invalid/logo")
        let disk = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("hero-cache.json")
        try JSONEncoder().encode([oldHero.id: oldHero]).write(to: disk)
        model.seedIfEmpty(hero("same"))
        precondition(model.hero == hero("same"), "legacy disk art, logo and synopsis have no current grant")
        precondition(model.showsSeed)
        model.focus(hero("same"))
        precondition(!model.showsSeed, "a card that takes focus owns even the title Home picked")
        var titles: [String?] = []
        model.onHeroIDChange = { [unowned model] in
            precondition(model.showsReel == ($0?.id == "reel"), "the owner is known before the title changes")
            titles.append($0?.id)
        }
        model.present(hero("reel"))
        precondition(model.showsReel && !model.showsSeed && model.hero == hero("reel"), "Home moved on by itself")
        model.focus(hero("same"))
        precondition(!model.showsReel && model.hero == hero("reel"), "a card takes the page back as soon as it has focus")
        try await Task.sleep(for: .milliseconds(200))
        precondition(model.hero == hero("same"))
        model.present(hero("reel"))
        model.resetFocus()
        precondition(!model.showsReel && titles == ["reel", "same", "reel", nil])
        model.onHeroIDChange = nil
        model.seedIfEmpty(hero("same"))
        precondition(FocusedItemModel.cachedHero(for: "same") == nil)
        model.resetFocus()
        let registry = CoreBridge.shared
        registry.providers = ["https://first.invalid/manifest.json"]
        let original = TVArtworkAccess()!
        func note(_ access: TVArtworkAccess, _ art: String) {
            FocusedItemModel.noteMeta(access: access, id: "same", type: "movie", title: "same", backdrop: art,
                                      allowsUltraHD: true, releaseInfo: nil, imdbRating: "8", runtime: nil,
                                      overview: "from details", genres: nil)
        }
        note(original, "A")
        precondition(FocusedItemModel.addresses(hero("same"), access: original) == ["first.invalid"])
        let sparse = FocusedHero(id: "shared", type: "movie", title: "shared", backdrop: "seed", metaLine: "", overview: nil)
        let anotherPage = FocusedItemModel()
        let delayed = Gate()
        URLSession.shared.response = delayed
        anotherPage.seedIfEmpty(sparse)
        let staleCompletion = anotherPage.metadataCompletion
        await delayed.untilWaiting()
        model.seedIfEmpty(hero("same"))
        precondition(model.hero?.backdrop == "A" && model.hero?.overview == "from details")
        precondition(FocusedItemModel.cachedHero(for: "same")?.backdrop == "A")
        registry.grant = UUID()
        registry.providers = ["https://second.invalid/manifest.json"]
        precondition(FocusedItemModel.cachedHero(for: "same") == nil)
        let replacement = TVArtworkAccess()!
        precondition(FocusedItemModel.addresses(hero("same"), access: replacement) == ["second.invalid"])
        precondition(FocusedItemModel.addresses(hero("same"), access: original).isEmpty)
        let fresh = Gate()
        URLSession.shared.response = fresh
        let currentPage = FocusedItemModel()
        currentPage.seedIfEmpty(sparse)
        await fresh.untilWaiting()
        precondition(URLSession.shared.hosts == ["first.invalid", "second.invalid"])
        fresh.release("verified")
        await currentPage.metadataCompletion?.value
        delayed.release("stale")
        await staleCompletion?.value
        URLSession.shared.response = nil
        precondition(anotherPage.hero?.backdrop == "seed" && currentPage.hero?.backdrop == "verified")
        precondition(FocusedItemModel.cachedHero(for: "shared")?.backdrop == "verified")
        for (index, fields) in [#""id":"other","type":"movie","#, #""type":"series","#, #""id":null,"#,
                                #""type":false,"#, #""id":"matched","type":"movie","#].enumerated() {
            let matches = index == 4
            let name = matches ? "matched" : "title-\(index)"
            let item = FocusedHero(id: name, type: "movie", title: name, backdrop: "seed", metaLine: "", overview: nil)
            let candidate = FocusedItemModel()
            let next = Gate()
            URLSession.shared.identity = fields
            URLSession.shared.response = next
            candidate.seedIfEmpty(item)
            await next.untilWaiting()
            next.release("returned")
            await candidate.metadataCompletion?.value
            precondition(candidate.hero?.backdrop == (matches ? "returned" : "seed"), "metadata identity \(index)")
            precondition(FocusedItemModel.cachedHero(for: name)?.overview == (matches ? "returned" : nil))
        }
        URLSession.shared.response = nil
        URLSession.shared.identity = ""
        try await sharedHeroRequests()
        await busyPool()
        model.seedIfEmpty(hero("same"))
        precondition(model.hero == hero("same"))
        note(replacement, "B")
        note(original, "stale")
        precondition(FocusedItemModel.cachedHero(for: "same")?.backdrop == "B")
        ProfileStore.shared.active?.isKids = true
        precondition(FocusedItemModel.cachedHero(for: "same") == nil)
        model.seedIfEmpty(hero("same"))
        precondition(model.hero == hero("same"))
        ProfileStore.shared.active?.disabledAddons = registry.providers
        precondition(FocusedItemModel.addresses(hero("same"), access: TVArtworkAccess()!).isEmpty)
        registry.grant = UUID()
        registry.providers = ["https://type.invalid/manifest.json", "https://prefix.invalid/manifest.json",
                              "https://override.invalid/manifest.json", "https://other.invalid/manifest.json",
                              "https://malformed.invalid/manifest.json"]
        registry.manifests = [
            registry.providers[0]: ["types": ["series"], "resources": ["meta"]],
            registry.providers[1]: ["idPrefixes": ["tv:"], "resources": ["meta"]],
            registry.providers[2]: ["types": ["series"], "idPrefixes": ["tv:"],
                                    "resources": [["name": "meta", "types": ["movie"], "idPrefixes": ["a:"]]]],
            registry.providers[3]: ["resources": ["stream"]],
            registry.providers[4]: ["resources": [["name": "meta", "types": "series"]]]
        ]
        let limited = TVArtworkAccess()!
        precondition(FocusedItemModel.addresses(hero("a:1"), access: limited) == ["override.invalid"],
                     "a malformed declaration cannot broaden the metadata grant or block healthy providers")
        precondition(FocusedItemModel.addresses(hero("tv:1"), access: limited) == ["prefix.invalid"])
        precondition(FocusedItemModel.addresses(hero("tt123"), access: limited).isEmpty)
        ProfileStore.shared.active = UserProfile()
        registry.providers = []
        registry.grant = UUID()
        model.resetFocus()
        model.seedIfEmpty(hero("previous"))
        var trailers: [String?] = []
        model.onHeroIDChange = { trailers.append($0?.id) }
        model.focusServer("one", hero: nil)
        model.seedIfEmpty(hero("unrelated"))
        precondition(model.hero == nil && trailers == [nil], "a title-only selection must retire the previous trailer")
        model.refreshServer("one", hero: hero("one"))
        await model.settle()
        precondition(model.hero?.id == "one", "the poster arrived with no second focus movement")
        model.refreshServer("one", hero: nil)
        precondition(model.hero == nil && trailers == [nil, "one", nil], "an artwork opt-out retires the visible hero")
        model.refreshServer("one", hero: hero("one"))
        model.retireServer("one")
        model.refreshServer("one", hero: hero("late"))
        await model.settle()
        precondition(model.hero == nil, "removed selection ignored its late poster")
        model.focusServer("one", hero: hero("one"))
        model.focus(hero("other"))
        model.retireServer("one")
        model.refreshServer("one", hero: hero("late"))
        await model.settle()
        precondition(model.hero?.id == "other", "removing a previous server card cannot take over a later focus")
        model.onHeroIDChange = nil
        model.resetFocus()
        model.seedIfEmpty(hero("A"))
        let first = model.artworkID
        model.focus(hero("B"))
        let pendingB = model.focusWork
        model.focus(hero("B"))
        guard pendingB != nil, pendingB === model.focusWork else {
            print("FAIL repeated focus restarted the dwell for the very same card")
            exit(1)
        }
        print("PASS repeated focus retains the original pending update")
        model.focus(hero("A"))
        await model.settle()
        precondition(model.hero?.id == "A" && model.artworkID == first, "B must be cancelled on A-B-A")
        model.focus(hero("B"))
        model.focus(hero("C"))
        await model.settle()
        precondition(model.hero?.id == "C" && !model.permitsArtwork(first))
        let accepted = model.artworkID
        precondition(model.permitsArtwork(accepted))
        var annotated = hero("C")
        annotated.genreLine = "Comedy"
        model.focus(annotated)
        await model.settle()
        precondition(model.hero == annotated && model.artworkID == accepted,
                     "text-only updates should not restart either artwork request")
        print("PASS metadata refresh preserves artwork identity")
        model.focus(hero("hidden"))
        model.suspendArtwork()
        await model.settle()
        precondition(model.hero?.id == "C" && !model.permitsArtwork(accepted))
        let returned = model.artworkID
        precondition(model.permitsArtwork(returned))
        model.focus(hero("filtered"))
        model.resetFocus()
        await model.settle()
        precondition(model.hero == nil && !model.permitsArtwork(returned))
        model.seedIfEmpty(hero("C"))
        precondition(!model.permitsArtwork(returned))
        let reseeded = model.artworkID
        let profiles = ProfileStore.shared
        profiles.active?.isKids = true
        precondition(!model.permitsArtwork(reseeded))
        model.resetFocus()
        model.seedIfEmpty(hero("K"))
        precondition(model.permitsArtwork(model.artworkID))
        profiles.needsPicker = true
        precondition(!model.permitsArtwork(model.artworkID))
        profiles.needsPicker = false
        profiles.active?.pin = "fixture"
        precondition(!model.permitsArtwork(model.artworkID))
        profiles.active = UserProfile()
        model.seedIfEmpty(hero("P"))
        precondition(model.hero?.id == "P")
        profiles.active?.disabledAddons = ["hidden"]
        precondition(!model.permitsArtwork(model.artworkID))
        profiles.main = UserProfile(isOwner: true)
        model.seedIfEmpty(hero("inherited"))
        precondition(model.permitsArtwork(model.artworkID))
        profiles.main?.addonPreferences = ProfileAddonPreferences(disabledAddonURLsOverride: ["hidden"])
        precondition(!model.permitsArtwork(model.artworkID))
        model.seedIfEmpty(hero("new grant"))
        precondition(model.permitsArtwork(model.artworkID))
        LiveStationPrivacy.shared.revision = UUID()
        precondition(!model.permitsArtwork(model.artworkID), "a revoked station cannot retain its backdrop")
        model.seedIfEmpty(hero("fresh grant"))
        precondition(model.permitsArtwork(model.artworkID))
        model.focus(hero("stale"))
        CoreBridge.shared.grant = UUID()
        await model.settle()
        precondition(model.hero?.id != "stale" && !model.permitsArtwork(model.artworkID))
        model.seedIfEmpty(hero("fresh"))
        precondition(model.hero?.id == "fresh" && model.permitsArtwork(model.artworkID))
        let changed = model.artworkID
        profiles.active = UserProfile()
        precondition(!model.permitsArtwork(changed))
        CoreBridge.shared.grant = nil
        model.seedIfEmpty(hero("denied"))
        precondition(!model.permitsArtwork(model.artworkID))
        // The first rail can arrive before the viewer's grant. Its ID never changes.
        let initialArtwork = hero("initialArtwork")
        model.seedIfEmpty(initialArtwork)
        precondition(model.hero == nil)
        profiles.needsPicker = true
        CoreBridge.shared.grant = UUID()
        model.seedIfEmpty(initialArtwork)
        precondition(model.hero == nil)
        profiles.needsPicker = false
        model.seedIfEmpty(initialArtwork)
        precondition(model.hero == initialArtwork && model.permitsArtwork(model.artworkID))
        model.focus(hero("moved"))
        await model.settle()
        model.seedIfEmpty(initialArtwork)
        precondition(model.hero?.id == "moved", "a later ready event must preserve remote focus")
        let oldArtworkID = model.artworkID
        CoreBridge.shared.grant = UUID()
        model.seedIfEmpty(initialArtwork)
        precondition(!model.permitsArtwork(oldArtworkID) && model.hero == initialArtwork && model.permitsArtwork(model.artworkID))
        let home = try String(contentsOfFile: "app/SourcesTV/HomeView.swift", encoding: .utf8)
        for event in ["core.homeProfilePublished.receive(on: DispatchQueue.main)",
                      "core.$addons.dropFirst().receive(on: DispatchQueue.main)", "onChange(of: canSeedHero)"] {
            guard let start = home.range(of: event),
                  let end = home[start.upperBound...].range(of: "\n        }") else { fatalError("missing \(event)") }
            let retry = home[start.upperBound..<end.lowerBound]
            precondition(retry.contains("seedHeroIfEmpty()") && !retry.contains("seed()"),
                         "retry just the hero on \(event)")
        }
        print("PASS Home can retry unchanged artwork after grant, picker and registry changes")
        let shared = try String(contentsOfFile: "app/SourcesTV/SharedUI.swift", encoding: .utf8)
        let source = try String(contentsOfFile: "app/SourcesTV/DetailView.swift", encoding: .utf8)
        precondition(source.contains("maxPixel: CGFloat(size), grant: request.focus?.grant"))
        precondition(shared.contains("maxPixel: 1280, grant: access.id"))
        precondition(!shared.contains("hero-cache.json") && !shared.contains("configureMetaSources("))
        precondition(source.contains("FocusedItemModel.noteMeta(access: heroAccess"))
        print("PASS cold cache, grant-bound detail and shelf, same-count add-on replacement and late metadata")
        for name in ["DiscoverView", "LibraryView", "BrowseGridView", "HomeView", "LiveView"] {
            let caller = try String(contentsOfFile: "app/SourcesTV/\(name).swift", encoding: .utf8)
            precondition(caller.contains("BrowseHeroBackdrop(model: focusModel"), "missing live caller \(name)")
            if ["DiscoverView", "LibraryView", "BrowseGridView"].contains(name) {
                precondition(caller.contains("focusModel.resetFocus()"), "stale art after route switch on \(name)")
            }
        }
        for token in ["frame.display(for: request)", "frame.load(request", "frame.retire()", "PosterImageLoader.load("] {
            precondition(source.contains(token), "missing live backdrop connection \(token)")
        }
        for token in ["engineObservationActive", "ambientShowing", "scenePhase == .active", "backdropMode != .off",
                      "backdropMode == .animated && !reduceMotion", "model.permitsArtwork(", "profiles.$profiles",
                      "credentialScopeDidChangeNote", ".onDisappear", "model.suspendArtwork()", "trailer()", "detailsBlock(hero)"] {
            precondition(shared.contains(token), "missing hero guard \(token)")
        }
        print("PASS tvOS rapid focus, pending frame, failure, cancellation, routing, grants and detail fallbacks")
    }
}

import Foundation
import CryptoKit

// Test-only ABI and in-memory store are extracted unchanged from VortxNativeSessionTests.
// The real facade, session, resource bridge/projection and CoreDiscover decoder are compiled.
// SESSION_FIXTURES
// DISCOVER_MODELS

struct CoreMeta: Decodable {
    let id: String
    let type: String
}

private final class DiscoverRecoveryTransport: VortxResourceTransport, @unchecked Sendable {
    enum Response { case throwing, failed, ready(String), titles([(String, String)]), empty, heldFailure }
    final class Token: VortxResourceCancellation, @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func cancel() { lock.withLock { value = true } }
        var cancelled: Bool { lock.withLock { value } }
    }
    private let lock = NSLock()
    private var responses: [Response] = []
    private var requests: [VortxResourceRequest] = []
    private var sent: [String] = []
    var leaves: [String] { lock.withLock { sent } }
    private var held: Token?
    private var finishedHeld = 0
    let release = DispatchSemaphore(value: 0)
    func queue(_ response: Response) { lock.withLock { responses.append(response) } }
    var requestCount: Int { lock.withLock { requests.count } }
    var lastRequest: VortxResourceRequest? { lock.withLock { requests.last } }
    var heldStarted: Bool { lock.withLock { held != nil } }
    var heldCancelled: Bool { lock.withLock { held?.cancelled == true } }
    var heldFinished: Bool { heldFinishedCount != 0 }
    var heldFinishedCount: Int { lock.withLock { finishedHeld } }
    func makeCancellation() throws -> any VortxResourceCancellation { Token() }
    func load(_ requestJSON: String, cancellation: any VortxResourceCancellation) throws -> String {
        let input = try JSONDecoder().decode(VortxJSON.self, from: Data(requestJSON.utf8))
        let request = try input["request"]!.decode(VortxResourceRequest.self)
        let response: Response = lock.withLock {
            requests.append(request)
            sent.append((input["addons"]!.array![0]["id"]!.stringValue ?? "") + "/" + request.type)
            precondition(!responses.isEmpty, "Unexpected provider request")
            return responses.removeFirst()
        }
        let group: VortxJSON
        switch response {
        case .throwing: throw VortxNativeError.unavailable
        case .heldFailure:
            lock.withLock { held = cancellation as? Token }
            precondition(release.wait(timeout: .now() + 10) == .success)
            lock.withLock { finishedHeld += 1 }
            throw VortxNativeError.unavailable // Deliberately ignores cancellation.
        case .failed:
            group = .object(["addonId": input["addons"]!.array![0]["id"]!, "status": .string("error"),
                "error": .object(["code": .string("network")])])
        case .ready(let id):
            group = .object(["addonId": input["addons"]!.array![0]["id"]!, "status": .string("ready"),
                "content": .object(["metas": .array([.object(["id": .string(id), "type": .string("movie"), "name": .string(id)])])])])
        case .titles(let titles):
            let metas: [VortxJSON] = titles.map { id, type in
                .object(["id": .string(id), "type": .string(type), "name": .string(id)])
            }
            group = .object(["addonId": input["addons"]!.array![0]["id"]!, "status": .string("ready"),
                "content": .object(["metas": .array(metas)])])
        case .empty:
            group = .object(["addonId": input["addons"]!.array![0]["id"]!, "status": .string("ready"),
                "content": .object(["metas": .array([])])])
        }
        return String(decoding: try JSONEncoder().encode(VortxJSON.object([
            "kind": .string("resource_result"), "requestId": input["requestId"]!, "generation": input["generation"]!,
            "request": input["request"]!, "groups": .array([group]), "cancelled": .bool(false)])), as: UTF8.self)
    }
}

// Let the native projection settle before the Bridge mounts, as happens during
// a profile switch. No callback or synthetic state mutation fills the empty UI.
@MainActor
private final class LibraryScreenFixture {
    let facade: VortxNativeCoreFacade
    var library: String?
    var received: [VortxNativeCoreFacade.ChangeReceipt] = []
    init(_ facade: VortxNativeCoreFacade) { self.facade = facade }

    @discardableResult func dispatch(action: [String: Any], field: String) -> Bool {
        guard let bytes = try? JSONSerialization.data(withJSONObject: action) else { return false }
        return facade.dispatch(data: bytes, field: field)
    }
    func retainedLibraryRead() -> (VortxNativeCoreFacade.ChangeReceipt, VortxNativeCoreFacade)? {
        guard let read = facade.captureHostChange(fields: ["library"]) else { return nil }
        return (read, facade)
    }
    func receiveNativeLegacyHostSeed(_ receipt: VortxNativeCoreFacade.ChangeReceipt, origin: VortxNativeCoreFacade) {
        guard origin === facade, facade.acceptsChange(receipt, field: "library") else { return }
        library = receipt.profileID
        received.append(receipt)
    }
    // PRODUCTION_BRIDGE_LOAD_LIBRARY
}

@main private enum NativeDiscoverRecoveryTests {
    private static func check(_ result: @autoclosure () throws -> Bool, _ label: String) rethrows {
        let passed = try result()
        precondition(passed, label)
        print("PASS \(label)")
    }
    private static func eventually(_ predicate: @Sendable () -> Bool) async throws {
        for _ in 0..<500 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        preconditionFailure("Controlled request did not reach expected gate")
    }
    private static let registry: [VortxResourceAddon] = [.init(id: "fixture", transportUrl: "https://fixture.invalid/manifest.json",
        manifest: .object(["catalogs": .array(["popular", "other"].map { id in .object([
            "id": .string(id), "type": .string("movie"), "name": .string(id), "extra": .array([
                .object(["name": .string("genre"), "options": .array([.string("Drama")])]), .object(["name": .string("skip")]),
                .object(["name": .string("search")])])]) })]))]
    private static func make(_ transport: DiscoverRecoveryTransport, registry: [VortxResourceAddon] = registry,
                             account: String = "discover-fixture", viewer: String = "owner") async throws -> VortxNativeCoreFacade {
        let session = try VortxNativeSession(scope: .init(account: account, ownerProfileID: viewer), ownerName: "Owner",
            abi: SessionABI(), store: SessionStore(), transport: transport, allowNewAccount: true)
        return try await VortxNativeCoreFacade.create(session: session, registry: registry, changed: { _ in })
    }
    private static func request(id: String = "popular", extra: [[String]] = []) -> CoreRequest {
        .init(base: registry[0].transportUrl, path: .init(resource: "catalog", type: "movie", id: id, extra: extra))
    }
    private static func load(_ facade: VortxNativeCoreFacade, _ request: CoreRequest? = nil) throws {
        let args: VortxJSON = try request.map { .object(["request": try JSONDecoder().decode(VortxJSON.self, from: JSONEncoder().encode($0))]) } ?? .null
        let action: VortxJSON = .object(["action": .string("Load"), "args": .object(["model": .string("CatalogWithFilters"), "args": args])])
        try check(facade.dispatch(data: try JSONEncoder().encode(action), field: "discover"), "Discover request admitted")
    }
    private static func snapshot(_ facade: VortxNativeCoreFacade) throws -> CoreDiscover {
        try JSONDecoder().decode(CoreDiscover.self, from: facade.stateData("discover")!)
    }
    /// Two instances of the same add-on, two media types, and an explicit-only catalogue.
    /// Check the actual transport inputs, not just the rows that survived presentation.
    private static func searchControls() async throws {
        func provider(_ name: String, _ transport: String) -> VortxResourceAddon {
            .init(id: name, transportUrl: transport, manifest: .object([
                "id": .string("shared-id"), "name": .string("Shared"),
                "catalogs": .array(["movie", "series"].map { type in .object([
                    "id": .string("top"), "type": .string(type),
                    "extraSupported": .array([.string("search"), .string("skip")])
                ]) })
            ]))
        }
        let first = provider("first", "https://fixture.invalid/A/manifest.json")
        let second = provider("second", "https://fixture.invalid/a/manifest.json")
        let explicit = provider("explicit", "https://bingecat.com/stremio/fixture/manifest.json")
        let transport = DiscoverRecoveryTransport()
        let account = "search-fixture-" + UUID().uuidString
        let facade = try await make(transport, registry: [first, second, explicit], account: account)
        let search = Data(#"{"action":"Load","args":{"model":"CatalogsWithExtra","args":{"extra":[["search","bird"]]}}}"#.utf8)
        let all = Data(#"{"action":"CatalogsWithExtra","args":{"action":"LoadRange","args":{"start":0,"end":30}}}"#.utf8)
        let slot = "vortx.local.addonSearch.v1." + SHA256.hash(data: Data((account + "\0owner\0" + first.transportUrl).utf8))
            .map { String(format: "%02x", $0) }.joined()
        defer { UserDefaults.standard.removeObject(forKey: slot) }
        guard let original = facade.installedSearchChoice(for: first.transportUrl),
              let explicitChoice = facade.installedSearchChoice(for: explicit.transportUrl) else {
            preconditionFailure("Missing installed choices")
        }
        check(explicitChoice.explicitOnly && explicitChoice.allows("series") && original.allows("movie") &&
              original.allows("series") && facade.installedSearchChoice(for: "https://unknown.invalid") == nil,
              "default permissions only exist for active installations")
        check(facade.setInstalledSearch(false, type: "movie", for: first.transportUrl, replacing: original)
              && !facade.setInstalledSearch(true, type: "movie", for: first.transportUrl, replacing: original),
              "only the presented revision can edit the setting")
        check(UserDefaults.standard.stringArray(forKey: slot) == ["movie"] && transport.requestCount == 0,
              "only the exclusion is written under the opaque scoped key, without a query")
        for _ in 0..<3 { transport.queue(.titles([("hidden", "movie"), ("allowed", "series")])) }
        check(facade.dispatch(data: search, field: "search") && facade.dispatch(data: all, field: "search"),
              "installed Search controls accept the original query")
        await facade.settled()
        check(transport.leaves.sorted() == ["first/series", "second/movie", "second/series"],
              "only enabled installation and type pairs reach transport, excluding explicit-only sources")
        let plan = try JSONDecoder().decode(VortxJSON.self, from: facade.stateData("search")!)
        check(plan["catalogs"]?.array?.compactMap { $0.array?.first?["request"]?["base"] } ==
              [first, second, second].map { .string($0.transportUrl) }, "filtering preserves installed ranking")
        let firstContent = plan["catalogs"]?.array?.first?.array?.first?["content"]
        check(firstContent?["content"]?.array?.compactMap { $0["id"] } == [.string("allowed")] &&
              firstContent?["sourceCount"]?.projectedUInt64 == 2, "mixed replies exclude blocked types but preserve raw cursor counts")
        let page = facade.searchPageOptions(query: "bird", through: 30).first!
        transport.queue(.failed)
        check(facade.dispatchCatalogPage(field: "search", index: page.index, expectedGeneration: page.generation) ==
              .started(itemCount: 1, pageCount: 1), "allowed source can page by the original cursor")
        await facade.settled()
        let retry = facade.searchPageOptions(query: "bird", through: 30).first!
        check(retry.retry && transport.leaves.last == "first/series" && transport.lastRequest?.extra.last == ["skip", "2"],
              "the original selection owns a retry at the unfiltered offset")
        let option = facade.installedSearchChoice(for: first.transportUrl)!
        check(facade.setInstalledSearch(false, type: "series", for: first.transportUrl, replacing: option),
              "second type can be withdrawn independently")
        check(facade.dispatchCatalogPage(field: "search", index: retry.index, expectedGeneration: retry.generation) == .rejected &&
              !facade.dispatch(data: all, field: "search") && transport.requestCount == 4 &&
              facade.searchPageOptions(query: "bird", through: 30).isEmpty, "withdrawal retires paging, retry and delayed ranges")
        let cleared = try JSONDecoder().decode(VortxJSON.self, from: facade.stateData("search")!)
        check(cleared["catalogs"] == .array([]) && cleared["selected"] == .null, "cached results and query retired together")
        let after = facade.installedSearchChoice(for: first.transportUrl)!
        check(!after.allows("movie") && !after.allows("series"), "both exclusions survive the second write")
        let home = Data(#"{"action":"Load","args":{"model":"CatalogsWithExtra","args":{"extra":[]}}}"#.utf8)
        check(facade.dispatch(data: home, field: "board"), "Home still plans the installed catalogues")
        let homePlan = try JSONDecoder().decode(VortxJSON.self, from: facade.stateData("board")!)
        check(homePlan["catalogs"]?.array?.count == 6 && !facade.dispatch(data: search, field: "board"),
              "Home is unaffected and cannot route a query through its unfiltered range")
        try await facade.rebindRegistry([second], expected: facade.registryBinding!)
        check(facade.installedSearchChoice(for: first.transportUrl) == nil &&
              !facade.setInstalledSearch(true, type: "movie", for: first.transportUrl, replacing: after),
              "a removed installation loses permission and editor authority")
        try await facade.rebindRegistry([first, second], expected: facade.registryBinding!)
        check(!facade.setInstalledSearch(true, type: "movie", for: first.transportUrl, replacing: after),
              "reinstall cannot revive the stale editor")
        await facade.shutdown()

        let restored = try await make(DiscoverRecoveryTransport(), registry: [first], account: account)
        let saved = restored.installedSearchChoice(for: first.transportUrl)!
        check(!saved.allows("movie") && !saved.allows("series"), "exact installation choices persist across reopen")
        check(restored.setInstalledSearch(true, type: "series", for: first.transportUrl, replacing: saved) &&
              restored.installedSearchChoice(for: first.transportUrl)?.allows("movie") == false,
              "restoring Series does not clear the Movies exclusion")
        await restored.shutdown()
        for (namespace, profile) in [(account, "different-viewer"), (account + "-other", "owner")] {
            let isolated = try await make(DiscoverRecoveryTransport(), registry: [first], account: namespace, viewer: profile)
            check(isolated.installedSearchChoice(for: first.transportUrl)?.allows("movie") == true,
                  "other accounts and viewers do not inherit these exclusions")
            await isolated.shutdown()
        }
        UserDefaults.standard.set("invalid", forKey: slot)
        let malformed = try await make(DiscoverRecoveryTransport(), registry: [first], account: account)
        let closed = malformed.installedSearchChoice(for: first.transportUrl)!
        check(!closed.allows("movie") && !closed.allows("series"), "malformed local restrictions fail closed")
        await malformed.shutdown()
        UserDefaults.standard.removeObject(forKey: slot)

        func restricted(_ id: String, _ rules: [String: VortxJSON]) -> VortxResourceAddon {
            guard case .object(var manifest) = first.manifest else { preconditionFailure() }
            manifest.merge(rules) { _, new in new }
            return .init(id: id, transportUrl: "https://fixture.invalid/\(id)/manifest.json", manifest: .object(manifest))
        }
        let scoped = restricted("scoped", ["resources": .array([.object([
            "name": .string("catalog"), "types": .array([.string("series")])])])])
        let limited = restricted("limited", ["types": .array([.string("movie")]), "resources": .array([.string("catalog")])])
        let streams = restricted("streams", ["resources": .array([.string("stream")])])
        let bad = restricted("malformed", ["catalogs": .array([.object([
            "id": .string("top"), "type": .string("movie"),
            "extra": .array([.object(["name": .string("search"), "options": .integer(7)])])
        ])])])
        // Installed manifests can encode omitted global or per-resource types as [].
        // A genuine Search extra still owns that exact catalogue after a restart.
        let normalized = restricted("normalized", ["resources": .array([]), "types": .array([])])
        let typed = restricted("typed", ["resources": .array([.object([
            "name": .string("catalog"), "types": .array([])])]), "types": .array([.string("series")])])
        let noSearch = restricted("home", ["resources": .array([]), "types": .array([]),
            "catalogs": .array([.object(["id": .string("popular"), "type": .string("movie")])])])
        let invalid = restricted("invalid", ["types": .array([.bool(false)])])
        let normalizedTransport = DiscoverRecoveryTransport()
        let normal = try await make(normalizedTransport, registry: [normalized, typed, noSearch, invalid])
        for query in ["From", "Spider-Man: Far From Home"] {
            for _ in 0..<3 { normalizedTransport.queue(.titles([(query, "series")])) }
            let body = Data(#"{"action":"Load","args":{"model":"CatalogsWithExtra","args":{"type":null,"extra":[["search","\#(query)"]]}}}"#.utf8)
            check(normal.dispatch(data: body, field: "search") && normal.dispatch(data: all, field: "search"),
                  "full title dispatched")
            await normal.settled()
            check(normalizedTransport.leaves.suffix(3).sorted() == ["normalized/movie", "normalized/series", "typed/series"],
                  "normalized manifests preserve title search without adding browse-only or invalid providers")
            let page = try JSONDecoder().decode(CoreBoardState.self, from: normal.stateData("search")!)
            check(page.catalogs.flatMap { $0 }.flatMap { $0.content?.ready ?? [] }.contains { $0.id == query },
                  "the current movie or series title reaches the search board")
        }
        await normal.shutdown()

        let proposals = DiscoverRecoveryTransport()
        for _ in 0..<7 { proposals.queue(.empty) }
        let scopedFacade = try await make(proposals, registry: [scoped, limited, streams, bad], account: account)
        check(scopedFacade.dispatch(data: search, field: "search") && scopedFacade.dispatch(data: all, field: "search"),
              "capability-constrained search dispatched")
        await scopedFacade.settled()
        check(proposals.leaves.sorted() == ["limited/movie", "scoped/series"],
              "manifest resources, media types and malformed extras cannot bypass displayed Search controls")
        await scopedFacade.shutdown()

        let hidden = provider("hidden", "https://FIXTURE.invalid/A/manifest.json")
        let inherited = Set(ProfileAddonPreferencesPolicy.disabled(override: nil, inherited: [first.transportUrl]))
        let visibility = DiscoverRecoveryTransport()
        for _ in 0..<4 { visibility.queue(.empty) }
        let visible = try await make(visibility, registry: [hidden, second], account: account)
        check(visible.dispatchSearch(data: search, registry: visible.registryBinding!, hidden: inherited) { true }
              && visible.dispatch(data: all, field: "search"), "effective visibility captured at submission")
        await visible.settled()
        check(inherited.count == 1 && visibility.leaves.sorted() == ["second/movie", "second/series"],
              "inherited hidden source cannot receive a search under a case-variant host")
        let withheld = Set([first.transportUrl, second.transportUrl])
        check(visible.dispatchSearch(data: search, registry: visible.registryBinding!, hidden: withheld) { true }
              && visible.dispatch(data: all, field: "search"), "a fully hidden installation list settles")
        await visible.settled()
        let empty = try JSONDecoder().decode(VortxJSON.self, from: visible.stateData("search")!)
        check(empty["catalogs"] == .array([]) && visibility.requestCount == 2, "no new transport when all are hidden")
        let viewer = DiscoverRecoveryTransport.Token()
        check(visible.dispatchSearch(data: search, registry: visible.registryBinding!, hidden: []) { !viewer.cancelled },
              "an eligible viewer can plan a new search")
        viewer.cancel()
        _ = visible.dispatch(data: all, field: "search")
        await visible.settled()
        check(visibility.requestCount == 2, "revoked visibility prevents delayed range requests")
        await visible.shutdown()

        let stalled = DiscoverRecoveryTransport()
        let extra = provider("third", "https://fixture.invalid/other/manifest.json")
        let deferred = try await make(stalled, registry: [first, second, extra], account: account)
        let originalDeferred = deferred.installedSearchChoice(for: first.transportUrl)!
        for _ in 0..<4 { stalled.queue(.heldFailure) }
        for _ in 0..<2 { stalled.queue(.empty) }
        check(deferred.dispatch(data: search, field: "search") && deferred.dispatch(data: all, field: "search"),
              "four held workers leave two deferred requests")
        try await eventually { stalled.requestCount == 4 && stalled.heldStarted }
        check(deferred.setInstalledSearch(false, type: "movie", for: first.transportUrl, replacing: originalDeferred),
              "a settings change cancels the in-flight selection")
        try await eventually { stalled.heldCancelled }
        for _ in 0..<4 { stalled.release.signal() }
        try await eventually { stalled.heldFinishedCount == 4 }
        await deferred.settled()
        let retired = try JSONDecoder().decode(VortxJSON.self, from: deferred.stateData("search")!)
        check(stalled.requestCount == 4 && retired["catalogs"] == .array([]),
              "late results and queued legs stay retired even if transport ignores cancellation")
        await deferred.shutdown()
    }
    @MainActor private static func switchLibrary() async throws {
        let facade = try await make(DiscoverRecoveryTransport())
        let screen = LibraryScreenFixture(facade)
        let old = facade.captureHostChange(fields: ["library"])!
        for profile in ["kid", "owner", "kid"] {
            let action = Data(#"{"action":"Vortx","args":{"type":"switch_profile","id":"\#(profile)"}}"#.utf8)
            check(facade.dispatch(data: action, field: nil), "profile switch admitted")
            await facade.settled()
            screen.library = nil
            let accepted = screen.received.count
            screen.loadLibrary()
            check(screen.library == profile && screen.received.count == accepted + 1,
                  "mount the already acknowledged library without requiring restart or a second change")
            screen.loadLibrary()
            check(screen.received.count == accepted + 1, "mounted Library suppresses duplicate publications")
            check(!facade.acceptsChange(old, field: "library"), "a previous viewer cannot repopulate the Library")
        }
        await facade.shutdown()
    }

    static func main() async throws {
        try await switchLibrary()
        try await searchControls()
        let transport = DiscoverRecoveryTransport(), facade = try await make(transport)
        let genre = request(extra: [["genre", "Drama"]])
        transport.queue(.throwing)
        try load(facade, genre)
        await facade.settled()
        let failed = try snapshot(facade)
        check(failed.hasFailedPage && !failed.isLoadingPage && failed.items.isEmpty, "thrown first page settles as decodable failure")
        check(failed.retryRequest == genre, "failure preserves exact selected genre request")
        check(failed.selectable.catalogs.first?.selected == true && failed.selectable.extra.first?.options.last?.selected == true,
              "failure preserves catalog and genre controls")
        transport.queue(.ready("first"))
        try load(facade, failed.retryRequest)
        await facade.settled()
        let recovered = try snapshot(facade)
        check(recovered.items.map(\.id) == ["first"] && !recovered.hasFailedPage && !recovered.isLoadingPage && recovered.retryRequest == nil,
              "exact Retry reaches success and clears terminal error")
        check(transport.lastRequest?.extra == [["genre", "Drama"]], "retry transport receives original genre")
        guard let errorGeneration = failed.pageGeneration else { preconditionFailure("Missing error receipt") }
        let staleRetry: VortxJSON = .object(["action": .string("Load"), "args": .object([
            "model": .string("CatalogWithFilters"), "args": .object([
                "pageGeneration": .string(errorGeneration),
                "request": try JSONDecoder().decode(VortxJSON.self, from: JSONEncoder().encode(genre))
            ])])])
        try check(!facade.dispatch(data: try JSONEncoder().encode(staleRetry), field: "discover"),
                  "a previous failure cannot restart a recovered selection")

        transport.queue(.failed)
        try load(facade, genre)
        await facade.settled()
        let refresh = try snapshot(facade)
        check(refresh.items.map(\.id) == ["first"] && refresh.hasFailedPage && !refresh.isLoadingPage,
              "returned Err retains last good catalog on refresh")
        transport.queue(.throwing)
        try load(facade, refresh.retryRequest)
        await facade.settled()
        try check(try snapshot(facade).items.map(\.id) == ["first"], "thrown refresh retains last good catalog")
        transport.queue(.ready("recovered"))
        try load(facade, try snapshot(facade).retryRequest)
        await facade.settled()

        transport.queue(.throwing)
        check(facade.dispatch(data: Data(#"{"action":"CatalogWithFilters","args":{"action":"LoadNextPage"}}"#.utf8), field: "discover"), "page admitted")
        await facade.settled()
        let pageError = try snapshot(facade)
        check(pageError.items.map(\.id) == ["recovered"] && pageError.hasFailedPage && !pageError.isLoadingPage, "failed next page settles without discarding first page")
        check(pageError.retryRequest?.path.extra == [["genre", "Drama"], ["skip", "1"]], "page retry preserves exact offset and genre")
        transport.queue(.ready("page-two"))
        try load(facade, pageError.retryRequest)
        await facade.settled()
        let paged = try snapshot(facade)
        check(paged.items.map(\.id) == ["recovered", "page-two"] && !paged.hasFailedPage, "retry replaces failed page and preserves preceding page")

        let oldReturn = paged.returnTarget(for: paged.items[0])
        let retired = Data(#"{"action":"CatalogWithFilters","args":{"action":"LoadNextPage","pageGeneration":"old-selection"}}"#.utf8)
        check(!facade.dispatch(data: retired, field: "discover"), "a delayed end event must not advance a replacement selection")

        let next = Data(#"{"action":"CatalogWithFilters","args":{"action":"LoadNextPage"}}"#.utf8)
        transport.queue(.titles([("a", "movie"), ("b", "movie"), ("a", "movie")]))
        try load(facade, genre)
        await facade.settled()
        let first = try snapshot(facade)
        check(first.items.map(\.id) == ["a", "b"], "first page keeps the first occurrence of each title")
        check(first.selectable.nextPage?.request.path.extra == [["genre", "Drama"], ["skip", "3"]], "first raw count includes overlaps")
        transport.queue(.titles([("b", "movie"), ("c", "movie"), ("a", "series")]))
        check(first.restoredTitle(oldReturn) == nil, "a replacement catalogue rejects a retired focus target")
        let firstReturn = first.returnTarget(for: first.items[0])
        check(first.restoredTitle(.init(root: "retired", type: "movie", id: "a")) == nil,
              "a new selection with the same typed title still retires focus")
        guard let generation = first.pageGeneration else { preconditionFailure("Missing catalogue receipt") }
        let authenticatedNext = Data(#"{"action":"CatalogWithFilters","args":{"action":"LoadNextPage","pageGeneration":"\#(generation)"}}"#.utf8)
        check(facade.dispatch(data: authenticatedNext, field: "discover"), "overlap page admitted")
        await facade.settled()
        let overlap = try snapshot(facade)
        check(overlap.items.map { $0.type + "/" + $0.id } == ["movie/a", "movie/b", "movie/c", "series/a"], "typed identities survive overlaps")
        check(overlap.restoredTitle(firstReturn)?.id == "a", "a page append keeps the original title addressable")
        let seriesReturn = overlap.returnTarget(for: overlap.items[3])
        check(overlap.restoredTitle(seriesReturn)?.type == "series", "focus honours a typed identity when ids collide")
        var fills = CoreDiscover.FilteredFill()
        for _ in 0..<4 { check(fills.claim(visibleCount: 0), "a thin filtered page can continue") }
        check(!fills.claim(visibleCount: 0), "a sparse filter cannot page forever")
        check(!fills.claim(visibleCount: 24), "full results do not prefetch")
        check(fills.claim(visibleCount: 1), "new visible results reset the sparse page budget")
        check(overlap.selectable.nextPage?.request.path.extra == [["genre", "Drama"], ["skip", "6"]], "overlaps do not shift next offset")
        transport.queue(.titles([("c", "movie"), ("b", "movie")]))
        check(!facade.dispatch(data: authenticatedNext, field: "discover"), "previous page receipt is retired on append")
        check(facade.dispatch(data: next, field: "discover"), "repeated page admitted once")
        await facade.settled()
        let repeated = try snapshot(facade)
        check(repeated.items.count == 4 && repeated.selectable.nextPage == nil && !repeated.hasFailedPage, "reordered repeat ends paging")
        let count = transport.requestCount
        _ = facade.dispatch(data: next, field: "discover")
        await facade.settled()
        check(count == transport.requestCount, "end events after exhaustion cannot contact provider")

        let board = Data(#"{"action":"Load","args":{"model":"CatalogsWithExtra","args":{"extra":[]}}}"#.utf8)
        let hydrate = Data(#"{"action":"CatalogsWithExtra","args":{"action":"LoadRange","args":{"start":0,"end":0}}}"#.utf8)
        transport.queue(.titles([("a", "movie"), ("a", "movie")]))
        check(facade.dispatch(data: board, field: "board"), "board load accepted")
        check(facade.dispatch(data: hydrate, field: "board"), "first row requested")
        await facade.settled()
        transport.queue(.failed)
        check(facade.dispatchCatalogPage(field: "board", index: 0, expectedGeneration: "retired") == .rejected, "board rejects a replaced row")
        check(facade.dispatchCatalogPage(field: "board", index: 0) == .started(itemCount: 1, pageCount: 1), "board admission counts unique titles")
        await facade.settled()
        check(transport.lastRequest?.extra == [["skip", "2"]], "board cursor counts the raw provider page")
        transport.queue(.titles([("a", "movie"), ("b", "movie")]))
        check(facade.dispatchCatalogPage(field: "board", index: 0) == .started(itemCount: 1, pageCount: 1), "failed board page retries in place")
        await facade.settled()
        check(transport.lastRequest?.extra == [["skip", "2"]], "board retries the failed offset")
        transport.queue(.titles([("b", "movie"), ("a", "movie")]))
        check(facade.dispatchCatalogPage(field: "board", index: 0) == .started(itemCount: 2, pageCount: 2), "retry replaces the error")
        await facade.settled()
        check(facade.dispatchCatalogPage(field: "board", index: 0) == .exhausted, "board ends on a reordered repeat")

        let second = Data(#"{"action":"CatalogsWithExtra","args":{"action":"LoadRange","args":{"start":1,"end":1}}}"#.utf8)
        transport.queue(.throwing)
        check(facade.dispatch(data: second, field: "board"), "a new Home row can fail separately")
        await facade.settled()
        let before = try JSONDecoder().decode(VortxJSON.self, from: facade.stateData("board")!)["catalogs"]!.array!
        guard case .string(let generation) = before[1].array?.first?["pageGeneration"] else {
            preconditionFailure("Missing first page error receipt")
        }
        let priorCalls = transport.requestCount
        transport.queue(.ready("recovered"))
        check(facade.dispatchCatalogPage(field: "board", index: 1, expectedGeneration: generation) ==
              .started(itemCount: 0, pageCount: 0), "a failed first Home page can be retried on its own")
        await facade.settled()
        let after = try JSONDecoder().decode(VortxJSON.self, from: facade.stateData("board")!)["catalogs"]!.array!
        check(after[0] == before[0] && after[1].array?.count == 1 &&
              after[1].array?.first?["content"]?["content"]?.array?.first?["id"] == .string("recovered"),
              "first-page retry replaces only the failed row without resetting peers")
        check(transport.requestCount == priorCalls + 1 && transport.lastRequest?.id == "other" &&
              transport.lastRequest?.extra == [], "the first page never starts from a guessed offset")
        check(facade.dispatchCatalogPage(field: "board", index: 1, expectedGeneration: generation) == .rejected,
              "an old failure cannot restart a recovered row")

        let search = Data(#"{"action":"Load","args":{"model":"CatalogsWithExtra","args":{"extra":[["search","bird"]]}}}"#.utf8)
        check(facade.dispatch(data: search, field: "search"), "Search query accepted")
        transport.queue(.titles([("a", "movie"), ("a", "movie")]))
        check(facade.dispatch(data: hydrate, field: "search"), "healthy Search row requested")
        await facade.settled()
        transport.queue(.failed)
        check(facade.dispatch(data: second, field: "search"), "failed Search peer requested")
        await facade.settled()
        let choices = facade.searchPageOptions(query: "bird", through: 30)
        check(choices.map(\.index) == [0, 1] && choices.map(\.retry) == [false, true],
              "healthy Search sources progress independently of failed ones")
        check(facade.searchPageOptions(query: "bird", through: 0).count == 1 &&
              facade.searchPageOptions(query: "other", through: 30).isEmpty, "Search actions require the exact query and requested range")
        let healthy = choices[0], retry = choices[1]
        transport.queue(.titles([("a", "movie"), ("a", "series")]))
        check(facade.dispatchCatalogPage(field: "search", index: healthy.index, expectedGeneration: healthy.generation) ==
              .started(itemCount: 1, pageCount: 1), "Search can continue just one chosen row")
        await facade.settled()
        check(transport.lastRequest?.extra == [["search", "bird"], ["skip", "2"]],
              "Search advances by raw count without losing its query")
        check(facade.dispatchCatalogPage(field: "search", index: healthy.index, expectedGeneration: healthy.generation) == .rejected,
              "an old Search end event cannot advance the replacement page")
        transport.queue(.titles([("a", "series"), ("a", "movie")]))
        check(facade.dispatchCatalogPage(field: "search", index: healthy.index) == .started(itemCount: 2, pageCount: 2),
              "same ID across types remains distinct on Search")
        await facade.settled()
        check(facade.searchPageOptions(query: "bird", through: 30) == [retry],
              "repeated Search set ends without consuming the failed peer")
        transport.queue(.empty)
        check(facade.dispatchCatalogPage(field: "search", index: retry.index, expectedGeneration: retry.generation) ==
              .started(itemCount: 0, pageCount: 0), "failed Search source retries in isolation")
        await facade.settled()
        check(transport.lastRequest?.extra == [["search", "bird"]] && facade.searchPageOptions(query: "bird", through: 30).isEmpty,
              "exhausted and retried-empty sources offer no Search actions")

        transport.queue(.heldFailure)
        try load(facade, genre)
        try await eventually { transport.heldStarted }
        transport.queue(.ready("other-selection"))
        try load(facade, request(id: "other"))
        await facade.settled()
        check(transport.heldCancelled, "superseding selection cancels old transport")
        transport.release.signal()
        try await eventually { transport.heldFinished }
        try await Task.sleep(nanoseconds: 30_000_000)
        try check(try snapshot(facade).items.map(\.id) == ["other-selection"] && !snapshot(facade).hasFailedPage,
              "late failed response cannot replace newer selection")
        transport.queue(.empty)
        try load(facade, request(id: "other"))
        await facade.settled()
        let empty = try snapshot(facade)
        check(empty.items.isEmpty && !empty.isLoadingPage && !empty.hasFailedPage, "successful empty page settles as empty")
        await facade.shutdown()

        let contextTransport = DiscoverRecoveryTransport(), context = try await make(contextTransport)
        contextTransport.queue(.heldFailure)
        try load(context)
        try await eventually { contextTransport.heldStarted }
        check(context.dispatch(data: Data(#"{"action":"Vortx","args":{"type":"switch_profile","id":"kid"}}"#.utf8), field: nil), "profile transition admitted")
        await context.settleNativeMutations()
        check(context.stateData("discover") == nil && contextTransport.heldCancelled, "profile change invalidates Discover and cancels old request")
        contextTransport.release.signal()
        try await eventually { contextTransport.heldFinished }
        await context.settled()
        check(context.stateData("discover") == nil, "late failed old-profile response cannot restore old Discover")
        await context.shutdown()

        let legacyExtras = DiscoverRecoveryTransport()
        let legacyRegistry = [VortxResourceAddon(id: "fixture", transportUrl: registry[0].transportUrl,
            manifest: .object(["catalogs": .array([
                .object(["id": .string("search-only"), "type": .string("movie"),
                         "extraRequired": .array([.string("search")]), "extraSupported": .array([.string("skip"), .string("search")])]),
                .object(["id": .string("plain"), "type": .string("movie")])
            ])]))]
        let legacy = try await make(legacyExtras, registry: legacyRegistry)
        legacyExtras.queue(.ready("plain"))
        try load(legacy)
        await legacy.settled()
        check(legacyExtras.lastRequest?.id == "plain", "a required legacy search extra cannot enter an unfiltered feed")
        try check(try snapshot(legacy).selectable.nextPage == nil, "a source without skip never offers a continuation")
        await legacy.shutdown()

        let cases = try JSONDecoder().decode(VortxJSON.self, from:
            Data(contentsOf: URL(fileURLWithPath: "tests/fixtures/catalog-required-search.json")))
        let searchTransport = DiscoverRecoveryTransport()
        let required = try await make(searchTransport, registry: [
            VortxResourceAddon(id: "fixture", transportUrl: registry[0].transportUrl, manifest: cases)
        ])
        func plannedIDs() throws -> [VortxJSON] {
            let state = try JSONDecoder().decode(VortxJSON.self, from: required.stateData("search")!)
            return state["catalogs"]!.array!.compactMap { $0.array?.first?["request"]?["path"]?["id"] }
        }
        check(required.dispatch(data: search, field: "search"), "required-only Search plan accepted")
        try check(try plannedIDs() == cases["search"]?.array, "Search admits exactly the declarations satisfied by the query")
        searchTransport.queue(.failed)
        check(required.dispatch(data: hydrate, field: "search"), "required-only Search executes")
        await required.settled()
        check(searchTransport.lastRequest?.id == "required-only" && searchTransport.lastRequest?.extra == [["search", "bird"]],
              "only the requested query reaches the provider")
        searchTransport.queue(.ready("retried"))
        check(required.dispatchCatalogPage(field: "search", index: 0) == .started(itemCount: 0, pageCount: 0),
              "required-only Search retries a failed first page")
        await required.settled()
        check(searchTransport.lastRequest?.extra == [["search", "bird"]] &&
              required.dispatchCatalogPage(field: "search", index: 0) == .exhausted, "no invented offset")
        searchTransport.queue(.ready("first"))
        check(required.dispatch(data: second, field: "search"), "required Search with declared paging executes")
        await required.settled()
        searchTransport.queue(.empty)
        check(required.dispatchCatalogPage(field: "search", index: 1) == .started(itemCount: 1, pageCount: 1),
              "declared paging is still admitted")
        await required.settled()
        check(searchTransport.lastRequest?.id == "required-paged" &&
              searchTransport.lastRequest?.extra == [["search", "bird"], ["skip", "1"]], "paging retains the exact query")
        for id in ["bounded", "wrong-offset", "empty-offset-options"] {
            let index = try plannedIDs().firstIndex(of: .string(id))!
            let range = Data(#"{"action":"CatalogsWithExtra","args":{"action":"LoadRange","args":{"start":\#(index),"end":\#(index)}}}"#.utf8)
            searchTransport.queue(.titles([("a", "movie"), ("b", "movie")]))
            check(required.dispatch(data: range, field: "search"), "constrained Search row executes")
            await required.settled()
            check(searchTransport.lastRequest?.id == id, "the requested row owns the first page")
            if cases["pageable"]?.array?.contains(.string(id)) == true {
                searchTransport.queue(.ready("c"))
                check(required.dispatchCatalogPage(field: "search", index: index) == .started(itemCount: 2, pageCount: 1),
                      "an allowed raw offset can advance")
                await required.settled()
                check(searchTransport.lastRequest?.id == id &&
                      searchTransport.lastRequest?.extra == [["search", "bird"], ["skip", "2"]], "the same catalogue owns the continuation")
            }
            check(required.dispatchCatalogPage(field: "search", index: index) == .exhausted, "stop before a disallowed offset")
        }
        let blank = Data(#"{"action":"Load","args":{"model":"CatalogsWithExtra","args":{"extra":[["search","  "]]}}}"#.utf8)
        check(required.dispatch(data: blank, field: "search"), "blank query clears the plan")
        try check(try plannedIDs().isEmpty, "blank query cannot reach a Search provider")
        await required.shutdown()

        let noCatalogs = try await make(DiscoverRecoveryTransport(), registry: [])
        try load(noCatalogs)
        let noCatalog = try snapshot(noCatalogs)
        check(noCatalog.items.isEmpty && !noCatalog.isLoadingPage && noCatalog.selectable.catalogs.isEmpty,
              "no installed catalogs settles as decodable empty state")
        await noCatalogs.shutdown()
        print("PASS native Discover failure/retry production-source regression")
    }
}

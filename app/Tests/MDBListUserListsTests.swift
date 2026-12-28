// Compile with the production app/SourcesShared/MDBListUserLists.swift (Foundation and CryptoKit only).
// Android runs the same test-fixtures/mdblist-user-lists.json in MdbListUserListsFixtureTest.kt and the web
// runs it in src/lib/mdblist.lists.test.mjs, so every platform parses, pages, classifies and words the
// viewer's own MDBList lists identically. No network: every response comes from the fixture.
import Foundation

private func repositoryRoot() -> URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
}

private func fixture() throws -> [String: Any] {
    let data = try Data(contentsOf: repositoryRoot().appendingPathComponent("test-fixtures/mdblist-user-lists.json"))
    guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw NSError(domain: "fixture", code: 1)
    }
    return root
}

/// A fixture response: a JSON value body is serialised back to bytes, a string body is sent as is.
private func response(_ spec: [String: Any]) -> MDBListHTTPResponse {
    let status = spec["status"] as? Int ?? 0
    let headers = spec["headers"] as? [String: String] ?? [:]
    let body: Data
    if let text = spec["body"] as? String {
        body = Data(text.utf8)
    } else if let value = spec["body"] {
        body = (try? JSONSerialization.data(withJSONObject: value)) ?? Data()
    } else {
        body = Data()
    }
    return MDBListHTTPResponse(status: status, headers: headers, body: body)
}

/// Replays responses in order and records every URL asked for, so a test can prove the key only ever went
/// to the MDBList API host and that paging sent the cursor it was given.
private final class FixtureTransport: MDBListTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [Result<MDBListHTTPResponse, URLError>]
    private var asked: [URL] = []
    @MainActor var beforeReply: ((URL) -> Void)?

    init(_ responses: [MDBListHTTPResponse]) { queue = responses.map { .success($0) } }
    init(failing: URLError) { queue = [.failure(failing)] }

    var requests: [URL] { lock.lock(); defer { lock.unlock() }; return asked }

    func get(_ url: URL) async throws -> MDBListHTTPResponse {
        let next: Result<MDBListHTTPResponse, URLError>? = {
            lock.lock(); defer { lock.unlock() }
            asked.append(url)
            return queue.isEmpty ? nil : queue.removeFirst()
        }()
        guard let next else { throw URLError(.cannotConnectToHost) }
        await MainActor.run { beforeReply?(url) }
        return try next.get()
    }
}

/// Endless pages that each hand out a fresh cursor, to prove the page guard stops the loop.
private final class EndlessTransport: MDBListTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var requestCount: Int { lock.lock(); defer { lock.unlock() }; return count }

    func get(_ url: URL) async throws -> MDBListHTTPResponse {
        let page: Int = { lock.lock(); defer { lock.unlock() }; count += 1; return count }()
        let body: [String: Any] = [
            "movies": [["id": 900_000 + page, "rank": page, "title": "Page \(page)", "imdb_id": "tt9\(page)", "mediatype": "movie"]],
            "shows": [],
            "pagination": ["has_more": true, "next_cursor": "cursor-\(page)"],
        ]
        return MDBListHTTPResponse(status: 200, headers: ["X-Has-More": "true"],
                                   body: (try? JSONSerialization.data(withJSONObject: body)) ?? Data())
    }
}

private func query(_ url: URL) -> [String: String] {
    var out: [String: String] = [:]
    for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] {
        out[item.name] = item.value ?? ""
    }
    return out
}

private func optionalInt(_ any: Any?) -> Int? { any as? Int }
private func optionalString(_ any: Any?) -> String? { any as? String }

@main
private enum MDBListUserListsTests {
    static func main() async throws {
        var failures = 0
        var checks = 0
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            checks += 1
            if condition() { print("PASS: \(message)") } else { failures += 1; print("FAIL: \(message)") }
        }

        let fx = try fixture()
        let key = "KEY"
        expect(fx["version"] as? Int == 1, "fixture schema is version 1")
        expect(MDBListUserLists.host == fx["host"] as? String, "API host matches the fixture")
        expect(MDBListUserLists.shownListsKey == fx["shownListsKey"] as? String, "shown lists setting key matches every platform")
        expect(MDBListUserLists.maxShownLists == fx["maxShownLists"] as? Int, "shown list limit matches every platform")
        expect(MDBListUserLists.itemCap == fx["itemCap"] as? Int, "per list item cap matches every platform")
        expect(MDBListUserLists.maxPages == fx["maxPages"] as? Int, "page guard matches every platform")
        expect(MDBListUserLists.rowID(forList: 101) == "\(fx["rowIDPrefix"] as? String ?? "")101", "row ids use the shared prefix")

        // My lists: parse, quota from headers, request shape.
        let my = fx["myLists"] as? [String: Any] ?? [:]
        let myTransport = FixtureTransport([response(my)])
        let myResult = await MDBListUserLists.fetchMyLists(key: key, transport: myTransport)
        let expectedLists = (my["expected"] as? [[String: Any]] ?? []).map { row in
            MDBListUserList(id: optionalInt(row["id"]) ?? 0, name: optionalString(row["name"]) ?? "",
                            slug: optionalString(row["slug"]) ?? "", itemCount: optionalInt(row["itemCount"]) ?? -1,
                            isPrivate: row["isPrivate"] as? Bool ?? false, owner: optionalString(row["owner"]))
        }
        if case .success(let page) = myResult {
            expect(page.lists == expectedLists, "my lists keep valid lists, trim names and treat missing privacy as private")
            let q = my["expectedQuota"] as? [String: Any] ?? [:]
            expect(page.quota == MDBListQuota(limit: optionalInt(q["limit"]), remaining: optionalInt(q["remaining"]) ?? -1,
                                              resetEpochSeconds: optionalInt(q["resetEpochSeconds"])),
                   "my lists read the daily quota from the rate limit headers")
        } else {
            expect(false, "my lists fixture parses")
        }
        let myRequests = myTransport.requests
        let expectedMyRequest = my["expectedRequest"] as? [String: Any] ?? [:]
        expect(myRequests.count == 1, "my lists is one request")
        expect(myRequests.first?.host == MDBListUserLists.host && myRequests.first?.scheme == "https",
               "my lists goes to the MDBList API over https")
        expect(myRequests.first?.path == expectedMyRequest["path"] as? String, "my lists asks for /lists/user")
        expect(myRequests.first.map(query) == expectedMyRequest["query"] as? [String: String], "my lists sends only the key")

        // Items: two pages with a cursor, rank order, adult and season entries left out.
        let items = fx["items"] as? [String: Any] ?? [:]
        let pages = (items["pages"] as? [[String: Any]] ?? []).map(response)
        let itemsTransport = FixtureTransport(pages)
        let listID = optionalInt(items["listID"]) ?? 0
        let cap = optionalInt(items["cap"]) ?? 0
        let itemsResult = await MDBListUserLists.fetchItems(listID: listID, key: key, cap: cap, transport: itemsTransport)
        let expectedEntries = (items["expectedEntries"] as? [[String: Any]] ?? []).map { row in
            MDBListItemEntry(imdbID: optionalString(row["imdb"]), tmdbID: optionalInt(row["tmdb"]),
                             isSeries: row["type"] as? String == "series", title: optionalString(row["title"]),
                             year: optionalInt(row["year"]))
        }
        if case .success(let result) = itemsResult {
            expect(result.entries == expectedEntries, "list items follow rank order and drop adult, season and empty entries")
            expect(result.requestCount == 2, "list items follow the cursor to the second page")
            let q = items["expectedQuota"] as? [String: Any] ?? [:]
            expect(result.quota == MDBListQuota(limit: optionalInt(q["limit"]), remaining: optionalInt(q["remaining"]) ?? -1,
                                                resetEpochSeconds: optionalInt(q["resetEpochSeconds"])),
                   "list items keep the latest quota")
        } else {
            expect(false, "list items fixture parses")
        }
        let expectedItemRequests = items["expectedRequests"] as? [[String: Any]] ?? []
        let itemRequests = itemsTransport.requests
        expect(itemRequests.count == expectedItemRequests.count, "list items made the expected number of requests")
        for (index, url) in itemRequests.enumerated() where index < expectedItemRequests.count {
            expect(url.host == MDBListUserLists.host && url.scheme == "https", "list items page \(index + 1) stays on the MDBList API")
            expect(url.path == expectedItemRequests[index]["path"] as? String, "list items page \(index + 1) path")
            expect(query(url) == expectedItemRequests[index]["query"] as? [String: String], "list items page \(index + 1) query")
        }

        let capCase = items["capCase"] as? [String: Any] ?? [:]
        let capTransport = FixtureTransport(pages)
        let capResult = await MDBListUserLists.fetchItems(listID: listID, key: key, cap: optionalInt(capCase["cap"]) ?? 0,
                                                          transport: capTransport)
        if case .success(let result) = capResult {
            expect(result.entries.count == optionalInt(capCase["expectedCount"]), "a huge list stops at the cap")
            expect(capTransport.requests.count == optionalInt(capCase["expectedRequestCount"]), "the cap saves the next request")
        } else {
            expect(false, "cap case parses")
        }

        let unified = items["unifiedArrayPage"] as? [String: Any] ?? [:]
        let unifiedResult = await MDBListUserLists.fetchItems(listID: listID, key: key, cap: cap,
                                                              transport: FixtureTransport([response(unified)]))
        if case .success(let result) = unifiedResult {
            expect(result.entries.compactMap(\.imdbID) == unified["expectedImdbOrder"] as? [String],
                   "a flat item array is read in rank order")
        } else {
            expect(false, "flat item array parses")
        }

        let endless = EndlessTransport()
        let endlessResult = await MDBListUserLists.fetchItems(listID: listID, key: key, cap: 10_000, transport: endless)
        expect(endless.requestCount == MDBListUserLists.maxPages, "endless paging stops at the page guard")
        if case .success(let result) = endlessResult {
            expect(result.entries.count == MDBListUserLists.maxPages, "endless paging keeps what it read")
        } else {
            expect(false, "endless paging keeps a partial result")
        }

        let repeatedCursor: [String: Any] = ["movies": [["id": 1, "rank": 1, "title": "Loop", "imdb_id": "tt1", "mediatype": "movie"]],
                                             "pagination": ["has_more": true, "next_cursor": "same"]]
        let repeatData = (try? JSONSerialization.data(withJSONObject: repeatedCursor)) ?? Data()
        let repeatTransport = FixtureTransport(Array(repeating: MDBListHTTPResponse(status: 200, headers: [:], body: repeatData), count: 4))
        _ = await MDBListUserLists.fetchItems(listID: listID, key: key, cap: 10_000, transport: repeatTransport)
        expect(repeatTransport.requests.count == 2, "a repeated cursor ends paging")

        // Failures, including a redirect, which is never followed.
        for vector in fx["errors"] as? [[String: Any]] ?? [] {
            let name = vector["name"] as? String ?? "?"
            let transport = FixtureTransport([response(vector)])
            let result = await MDBListUserLists.fetchMyLists(key: key, transport: transport)
            if case .failure(let failure) = result {
                expect(failure.fixtureName == vector["expected"] as? String, "\(name) is \(vector["expected"] ?? "?")")
            } else {
                expect(false, "\(name) fails")
            }
            expect(transport.requests.count == 1 && transport.requests.allSatisfy { $0.host == MDBListUserLists.host },
                   "\(name) asked MDBList once and nothing else")
        }
        let offline = await MDBListUserLists.fetchMyLists(key: key, transport: FixtureTransport(failing: URLError(.notConnectedToInternet)))
        expect(offline == .failure(.network), "a transport failure is a network failure")
        let noKeyTransport = FixtureTransport([])
        let noKey = await MDBListUserLists.fetchMyLists(key: "   ", transport: noKeyTransport)
        expect(noKey == .failure(.missingKey) && noKeyTransport.requests.isEmpty, "a missing key never reaches the network")
        let badKeyTransport = FixtureTransport([])
        let badKey = await MDBListUserLists.fetchMyLists(key: "abc def\n", transport: badKeyTransport)
        expect(badKey == .failure(.invalidKey) && badKeyTransport.requests.isEmpty, "a malformed key never reaches the network")
        let dailyItems = await MDBListUserLists.fetchItems(
            listID: listID, key: key, cap: cap,
            transport: FixtureTransport([response((fx["errors"] as? [[String: Any]] ?? [])[1])]))
        expect(dailyItems == .failure(.dailyLimit), "list items report the daily limit")
        let oversized = MDBListHTTPResponse(status: 403, headers: ["X-RateLimit-Remaining": "0"],
                                            body: Data(count: MDBListUserLists.maxResponseBytes + 1))
        expect(oversized.body.isEmpty && MDBListUserLists.failure(for: oversized) == .forbidden &&
               MDBListUserLists.quota(from: oversized)?.remaining == 0, "oversized answers discard only the body")
        let atCap = MDBListHTTPResponse(status: 200, headers: [:], body: Data(count: MDBListUserLists.maxResponseBytes))
        expect(atCap.body.count == MDBListUserLists.maxResponseBytes, "the response cap remains inclusive")

        #if MDBLIST_MODEL_FIXTURES
        let suite = "mdblist-fixtures-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        @MainActor func settled(_ model: MDBListMyListsModel, afterFailure: Bool = false) async {
            for _ in 0..<1000 {
                await Task.yield()
                if afterFailure, case .failed = model.phase { continue }
                if model.phase != .idle && model.phase != .loading && model.loadingRows.isEmpty { return }
            }
            expect(false, "fixture model settled")
        }
        let errors = fx["errors"] as? [[String: Any]] ?? []
        for (index, expected) in [(1, MDBListFailure.dailyLimit), (7, .rateLimited), (0, .invalidKey), (3, .forbidden)] {
            defaults.set("[101,102]", forKey: MDBListUserLists.shownListsKey)
            let transport = FixtureTransport([response(my), pages[0], response(errors[index]), pages[1]])
            let model = MDBListMyListsModel(transport: transport, defaults: defaults)
            model.refreshNow()
            await settled(model)
            expect(transport.requests.count == 3, "\(expected) stops later list reads")
            expect(model.rowFailure == expected, "\(expected) is reported after page one")
            if expected == .invalidKey || expected == .forbidden {
                expect(ImportedCatalogs.shared.published.isEmpty, "a refused key publishes no private titles")
            } else {
                expect(ImportedCatalogs.shared.published.count == 1, "quota failure preserves page one")
                expect(model.quota?.remaining == (expected == .dailyLimit ? 0 : 412), "latest quota survives a cursor failure")
            }
        }
        for (status, expected) in [(503, MDBListFailure.dailyLimit), (200, .dailyLimit), (401, .invalidKey), (403, .forbidden)] {
            defaults.set("[101,102]", forKey: MDBListUserLists.shownListsKey)
            let first = MDBListHTTPResponse(status: status, headers: ["X-RateLimit-Remaining": "0"], body: Data("{".utf8))
            let transport = FixtureTransport([response(my), first, pages[1]])
            let model = MDBListMyListsModel(transport: transport, defaults: defaults)
            model.refreshNow()
            await settled(model)
            expect(transport.requests.count == 2, "HTTP \(status) with no quota stops later list reads")
            expect(model.rowFailure == expected, "HTTP \(status) reports exhaustion without masking a refused key")
            expect(ImportedCatalogs.shared.published.isEmpty, "unusable first page publishes nothing")
            if expected == .dailyLimit { expect(model.quota?.remaining == 0, "an exhausted quota is visible") }
        }
        for atList in [true, false] {
            defaults.set("[101,102]", forKey: MDBListUserLists.shownListsKey)
            let final = MDBListHTTPResponse(status: 200, headers: ["X-RateLimit-Remaining": "0"],
                                            body: atList ? response(my).body : pages[0].body)
            let transport = FixtureTransport(atList ? [final, pages[0], pages[1]] : [response(my), final, pages[1]])
            let model = MDBListMyListsModel(transport: transport, defaults: defaults)
            model.refreshNow()
            await settled(model)
            expect(transport.requests.count == (atList ? 1 : 2), "zero remaining stops requests after a successful response")
            expect(model.rowFailure == .dailyLimit && model.quota?.remaining == 0, "an exhausted quota is visible")
            expect(ImportedCatalogs.shared.published.count == (atList ? 0 : 1), "the last allowed response is used")
        }
        let lastAllowed = MDBListHTTPResponse(status: 200, headers: ["X-RateLimit-Remaining": "0"], body: pages[0].body)
        for (partial, failure) in [([lastAllowed], MDBListFailure.dailyLimit),
                                   ([pages[0], pages[0]], .badResponse), ([pages[0], response(errors[4])], .unavailable)] {
            defaults.set("[101]", forKey: MDBListUserLists.shownListsKey)
            let transport = FixtureTransport([response(my)] + pages + [response(my)] + partial)
            let model = MDBListMyListsModel(transport: transport, defaults: defaults)
            model.refreshNow()
            await settled(model)
            let complete = ImportedCatalogs.shared.published.first?.items.map(\.imdbID)
            model.refreshNow()
            for _ in 0..<1000 where transport.requests.count < 4 + partial.count || !model.loadingRows.isEmpty {
                await Task.yield()
            }
            expect(model.rowFailure == failure, "a partial refresh reports its cause")
            expect(complete?.count == expectedEntries.count && ImportedCatalogs.shared.published.first?.items.map(\.imdbID) == complete,
                   "a partial refresh keeps the last complete row")
        }
        for clearAt in [0, 1, 2] {
            defaults.set("[101,102]", forKey: MDBListUserLists.shownListsKey)
            let transport = FixtureTransport([response(my)] + pages + [pages[1]])
            let model = MDBListMyListsModel(transport: transport, defaults: defaults)
            let history = ServiceHealthHistory.shared
            let owner = UUID()
            history.activate(owner)
            transport.beforeReply = { [weak transport] _ in
                if transport?.requests.count == clearAt { history.clear(for: owner) }
            }
            model.refreshNow()
            if clearAt == 0 { history.clear(for: owner) }
            await settled(model)
            expect(transport.requests.count == 4, "clearing service activity leaves list refresh intact")
            expect(history.rows(for: owner).first { $0.service == .mdblist }?.state == .unknown,
                   "clear before or during a refresh fences subsequent list requests (step \(clearAt))")
            history.activate(nil)
        }
        for hidden in [101, 102] {
            defaults.set("[101,102]", forKey: MDBListUserLists.shownListsKey)
            let transport = FixtureTransport([response(my)] + pages + [pages[1]])
            let model = MDBListMyListsModel(transport: transport, defaults: defaults)
            transport.beforeReply = { [weak model] url in
                if url.path == "/lists/101/items" { model?.setShown(hidden, false) }
            }
            model.refreshNow()
            for _ in 0..<1000 where transport.requests.count < 3 || !model.loadingRows.isEmpty {
                await Task.yield()
            }
            let requests = transport.requests.filter { $0.path == "/lists/\(hidden)/items" }
            expect(requests.count == (hidden == 101 ? 1 : 0), "hiding a list cancels its queued pages")
            expect(ImportedCatalogs.shared.published.count == 1 && model.loadingRows.isEmpty, "other rows still finish")
        }
        for (reply, limit) in [(lastAllowed, MDBListFailure.dailyLimit), (response(errors[1]), .dailyLimit),
                               (response(errors[7]), .rateLimited), (response(errors[0]), .invalidKey),
                               (response(errors[3]), .forbidden)] {
            defaults.set("[101,102]", forKey: MDBListUserLists.shownListsKey)
            let transport = FixtureTransport([response(my), reply, pages[1]])
            let model = MDBListMyListsModel(transport: transport, defaults: defaults)
            transport.beforeReply = { [weak model] url in
                if url.path == "/lists/101/items" { model?.setShown(101, false) }
            }
            model.refreshNow()
            for _ in 0..<1000 where model.rowFailure == nil && transport.requests.count < 3 { await Task.yield() }
            expect(transport.requests.count == 2 && model.rowFailure == limit, "a hidden row retains account limits and revocation")
            if limit == .invalidKey || limit == .forbidden {
                expect(model.lists.isEmpty && model.shownIDs.isEmpty, "a late refusal clears the other list too")
            }
        }
        let stale = Array(901...910)
        defaults.set(MDBListUserLists.encodeShownLists(stale), forKey: MDBListUserLists.shownListsKey)
        let model = MDBListMyListsModel(transport: FixtureTransport([response(errors[4]), response(my)]), defaults: defaults)
        model.refreshNow()
        await settled(model)
        expect(model.shownIDs == stale, "unsuccessful refresh preserves choices")
        ApiKeys.shared.mdblist = "OTHER"
        model.refreshNow()
        await settled(model, afterFailure: true)
        expect(model.remainingSlots == 10, "successful key switch releases stale slots")
        expect(defaults.string(forKey: MDBListUserLists.shownListsKey) == "[]", "removed selections stay removed")
        ApiKeys.shared.mdblist = "KEY"
        let firstProfile = ProfileStore.shared.activeID
        let scopedTransport = FixtureTransport([response(my), pages[0], pages[1], response(errors[3])])
        let scoped = MDBListMyListsModel(transport: scopedTransport, defaults: defaults)
        scoped.loadForPicker()
        await settled(scoped)
        scoped.setShown(404, true)
        expect(scoped.shownIDs.isEmpty, "a stale or unknown picker selection is refused")
        scoped.setShown(101, true)
        for _ in 0..<1000 where ImportedCatalogs.shared.published.isEmpty { await Task.yield() }
        expect(scoped.shownIDs == [101] && ImportedCatalogs.shared.published.count == 1, "a chosen list paints its own row")
        ProfileStore.shared.activeID = UUID()
        let other = MDBListMyListsModel(transport: FixtureTransport([]), defaults: defaults)
        expect(other.shownIDs.isEmpty, "a second profile must opt in even with the same key")
        ProfileStore.shared.activeID = firstProfile
        let restored = MDBListMyListsModel(transport: FixtureTransport([]), defaults: defaults)
        expect(restored.shownIDs == [101], "returning to the same profile restores its choices")
        scoped.refreshNow()
        for _ in 0..<1000 {
            await Task.yield()
            if case .failed = scoped.phase { break }
        }
        expect(scoped.lists.isEmpty && scoped.shownIDs.isEmpty && ImportedCatalogs.shared.published.isEmpty,
               "a refused key clears private list names, choices and art")
        ProfileStore.shared.kids = true
        scoped.setShown(101, true)
        expect(scoped.shownIDs.isEmpty, "a stale tap on Kids cannot opt into a list")
        ProfileStore.shared.kids = false

        defaults.set("[101]", forKey: MDBListUserLists.shownListsKey)
        let switching = FixtureTransport([response(my)] + pages + [response(my)] + pages)
        let active = MDBListMyListsModel(transport: switching, defaults: defaults)
        active.start()
        await settled(active)
        expect(ImportedCatalogs.shared.published.count == 1, "an admitted adult has their own row")
        ProfileStore.shared.pickedThisLaunch = false
        for _ in 0..<1000 where !active.lists.isEmpty { await Task.yield() }
        expect(active.lists.isEmpty && ImportedCatalogs.shared.published.isEmpty,
               "the picker retires the old viewer before a new selection")
        ProfileStore.shared.pickedThisLaunch = true
        for _ in 0..<1000 where ImportedCatalogs.shared.published.isEmpty { await Task.yield() }
        expect(ImportedCatalogs.shared.published.count == 1, "the same adult can return to their rows")
        ProfileStore.shared.kids = true
        for _ in 0..<1000 where !active.lists.isEmpty { await Task.yield() }
        expect(active.lists.isEmpty && active.shownIDs.isEmpty && ImportedCatalogs.shared.published.isEmpty,
               "changing the same profile to Kids clears the screen")
        #endif

        // The key only ever goes to the MDBList API host.
        expect(MDBListUserLists.isMDBListAPI(URL(string: "https://api.mdblist.com/lists/user")!), "the API host is allowed")
        expect(!MDBListUserLists.isMDBListAPI(URL(string: "http://api.mdblist.com/lists/user")!), "plain http is refused")
        expect(!MDBListUserLists.isMDBListAPI(URL(string: "https://api.mdblist.com.example/lists/user")!), "a look-alike host is refused")
        expect(!MDBListUserLists.isMDBListAPI(URL(string: "https://user@api.mdblist.com/lists/user")!), "user info is refused")
        expect(!MDBListUserLists.isMDBListAPI(URL(string: "https://api.mdblist.com:8443/lists/user")!), "another port is refused")

        // Selection: only lists the current key owns, in MDBList order, capped.
        for vector in fx["selection"] as? [[String: Any]] ?? [] {
            let shown = MDBListUserLists.effectiveShown(stored: vector["stored"] as? [Int] ?? [],
                                                        available: vector["available"] as? [Int] ?? [])
            expect(shown == vector["expected"] as? [Int], "selection: \(vector["name"] as? String ?? "?")")
        }
        for vector in fx["storedSelection"] as? [[String: Any]] ?? [] {
            let raw = vector["raw"] as? String
            expect(MDBListUserLists.decodeShownLists(raw) == vector["expected"] as? [Int], "stored selection \(raw ?? "nil")")
        }
        expect(MDBListUserLists.decodeShownLists(nil) == [], "no stored selection is empty")
        expect(MDBListUserLists.decodeShownLists(MDBListUserLists.encodeShownLists([7, 3, 7])) == [7, 3],
               "the stored selection round trips without repeats")

        // Copy shared with Android and the web. No em or en dashes anywhere.
        let copy = fx["copy"] as? [String: String] ?? [:]
        let failuresByName: [String: MDBListFailure] = [
            "missingKey": .missingKey, "invalidKey": .invalidKey, "dailyLimit": .dailyLimit, "rateLimited": .rateLimited,
            "forbidden": .forbidden, "unavailable": .unavailable, "network": .network, "badResponse": .badResponse,
        ]
        for (name, failure) in failuresByName {
            expect(failure.message == copy[name], "copy for \(name)")
            expect(failure.fixtureName == name, "fixture name for \(name)")
        }
        expect(MDBListUserLists.kidsMessage == copy["kids"], "copy for Kids profiles")
        expect(MDBListUserLists.noListsMessage == copy["noLists"], "copy for an account with no lists")
        for vector in fx["quotaText"] as? [[String: Any]] ?? [] {
            let quota = MDBListQuota(limit: optionalInt(vector["limit"]), remaining: optionalInt(vector["remaining"]) ?? 0,
                                     resetEpochSeconds: nil)
            expect(MDBListUserLists.quotaText(quota) == vector["expected"] as? String, "quota text \(vector["expected"] ?? "?")")
        }
        for vector in fx["itemCountText"] as? [[String: Any]] ?? [] {
            expect(MDBListUserLists.itemCountText(optionalInt(vector["count"]) ?? 0) == vector["expected"] as? String,
                   "item count text \(vector["expected"] ?? "?")")
        }
        let allCopy = Array(copy.values) + failuresByName.values.map(\.message)
            + [MDBListUserLists.kidsMessage, MDBListUserLists.noListsMessage]
        expect(!allCopy.contains { $0.contains("\u{2013}") || $0.contains("\u{2014}") }, "no em or en dashes in the copy")

        // Key and profile changes: syncs and profile switches with the same key read nothing, only a real key
        // change drops rows, and only something to show (a chosen list or the open picker) sends a request.
        for vector in fx["credentialChanges"] as? [[String: Any]] ?? [] {
            let name = vector["name"] as? String ?? "?"
            let change = MDBListUserLists.credentialChange(
                previous: vector["previous"] as? String, current: vector["current"] as? String,
                isKids: vector["kids"] as? Bool ?? false, hasShownLists: vector["shownLists"] as? Bool ?? false,
                pickerOpen: vector["pickerOpen"] as? Bool ?? false)
            let dropRows = vector["dropRows"] as? Bool, reload = vector["reload"] as? Bool
            expect(change.dropRows == dropRows, "\(name): drops rows is \(dropRows.map { String($0) } ?? "?")")
            expect(change.reload == reload, "\(name): reloads is \(reload.map { String($0) } ?? "?")")
        }

        // Rows refresh by themselves at most every half hour, and only when a list is chosen.
        expect(Int((MDBListUserLists.refreshInterval * 1000).rounded()) == optionalInt(fx["refreshIntervalMs"]),
               "the automatic refresh interval matches every platform")
        for vector in fx["autoRefresh"] as? [[String: Any]] ?? [] {
            let last = optionalInt(vector["lastRefreshMs"]).map { Date(timeIntervalSince1970: Double($0) / 1000) }
            let now = Date(timeIntervalSince1970: Double(optionalInt(vector["nowMs"]) ?? 0) / 1000)
            let refresh = MDBListUserLists.shouldAutoRefresh(lastRefresh: last, now: now,
                                                             hasShownLists: vector["shownLists"] as? Bool ?? false)
            expect(refresh == vector["expected"] as? Bool, "automatic refresh: \(vector["name"] as? String ?? "?")")
        }

        // The fingerprint names a key in memory without being the key.
        let fingerprint = MDBListUserLists.keyFingerprint("KEY")
        expect(fingerprint.count == 16 && !fingerprint.contains("KEY"), "the key fingerprint is short and not the key")
        expect(fingerprint == MDBListUserLists.keyFingerprint("KEY") && fingerprint != MDBListUserLists.keyFingerprint("OTHER"),
               "the key fingerprint is stable and tells keys apart")

        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { exit(1) }
    }
}

import CryptoKit
import Foundation

// MARK: - Key-only MDBList lists (the viewer's own lists, read with the key they saved for ratings)

/// One of the viewer's own MDBList lists, from `GET /lists/user`.
///
/// Endpoints and shapes follow MDBList's public API reference (api.mdblist.com/docs, OpenAPI schema at
/// `/schema/?format=json`), read on 2026-12-13:
///   - `GET /lists/user?apikey=KEY` returns an array of `{ id, name, slug, items, likes, ... }`.
///   - `GET /lists/{listid}/items?apikey=KEY&limit=N&cursor=C` returns `{ movies, shows, pagination }`
///     with cursor paging (`pagination.next_cursor`, `pagination.has_more`, the `X-Has-More` header).
///   - Successful responses carry `X-RateLimit-Limit`, `X-RateLimit-Remaining`, `X-RateLimit-Reset`.
///   - Errors are `{ error }`: 401 for a missing or invalid key, 429 for the daily or five minute limit
///     (`Daily API limit exceeded!` or `API rate limit exceeded!`).
/// The same vectors run on Android and the web from `test-fixtures/mdblist-user-lists.json`.
struct MDBListUserList: Identifiable, Equatable, Hashable, Sendable {
    let id: Int
    let name: String
    let slug: String
    /// The list's total title count as MDBList reports it (a list may hold far more than VortX shows).
    let itemCount: Int
    /// Missing privacy is treated as private, the safe end.
    let isPrivate: Bool
    /// The owner's MDBList user name when the response names it.
    let owner: String?

    var rowID: String { MDBListUserLists.rowID(forList: id) }

    /// The list's page on MDBList when the owner is known, else the API address of the list (never sent
    /// anywhere; it only identifies the row on this device).
    var sourceURL: String {
        if let owner, MDBListUserLists.isSafeSegment(owner), MDBListUserLists.isSafeSegment(slug) {
            return "https://mdblist.com/lists/\(owner)/\(slug)".lowercased()
        }
        return "https://\(MDBListUserLists.host)/lists/\(id)"
    }
}

/// The daily request quota MDBList reports on every successful response.
struct MDBListQuota: Equatable, Sendable {
    let limit: Int?
    let remaining: Int
    let resetEpochSeconds: Int?
}

/// Why the viewer's lists could not be read. `message` is the copy every platform shows verbatim.
enum MDBListFailure: Error, Equatable, Sendable {
    case missingKey, invalidKey, dailyLimit, rateLimited, forbidden, unavailable, network, badResponse

    /// The shared fixture's name for this failure.
    var fixtureName: String {
        switch self {
        case .missingKey: return "missingKey"
        case .invalidKey: return "invalidKey"
        case .dailyLimit: return "dailyLimit"
        case .rateLimited: return "rateLimited"
        case .forbidden: return "forbidden"
        case .unavailable: return "unavailable"
        case .network: return "network"
        case .badResponse: return "badResponse"
        }
    }

    var message: String {
        switch self {
        case .missingKey: return "Add your MDBList API key in Settings to see your lists here."
        case .invalidKey: return "MDBList did not accept your API key. Check it in Settings and try again."
        case .dailyLimit: return "Your MDBList requests for today are used up. Your lists load again after midnight UTC."
        case .rateLimited: return "MDBList is busy right now. Try again in a few minutes."
        case .forbidden: return "MDBList would not share these lists with this key."
        case .unavailable: return "MDBList is not responding right now. Try again later."
        case .network: return "Could not reach MDBList. Check your connection and try again."
        case .badResponse: return "MDBList sent something VortX could not read. Try again later."
        }
    }
}

/// One title from a list page, before it is resolved to an engine id.
struct MDBListItemEntry: Equatable, Sendable {
    let imdbID: String?
    let tmdbID: Int?
    let isSeries: Bool
    let title: String?
    let year: Int?
}

/// A raw HTTP answer from the MDBList API. Header names are matched case-insensitively.
struct MDBListHTTPResponse: Sendable {
    let status: Int
    let headers: [String: String]
    let body: Data

    init(status: Int, headers: [String: String], body: Data) {
        self.status = status
        var lowered: [String: String] = [:]
        for (name, value) in headers { lowered[name.lowercased()] = value }
        self.headers = lowered
        // Preserve the status and quota headers when discarding an oversized body.
        self.body = body.count <= MDBListUserLists.maxResponseBytes ? body : Data()
    }

    func header(_ name: String) -> String? { headers[name.lowercased()] }
}

/// The one seam between this file and the network, so tests replay fixtures and production refuses redirects.
protocol MDBListTransport: Sendable {
    func get(_ url: URL) async throws -> MDBListHTTPResponse
}

/// What a key or profile change does to the rows: drop them, and whether to read them again.
struct MDBListCredentialChange: Equatable, Sendable {
    let dropRows: Bool
    let reload: Bool
}

struct MDBListMyLists: Equatable, Sendable {
    let lists: [MDBListUserList]
    let quota: MDBListQuota?
}

struct MDBListItemsResult: Equatable, Sendable {
    let entries: [MDBListItemEntry]
    let quota: MDBListQuota?
    let requestCount: Int
    let partialFailure: MDBListFailure?
}

/// A parsed list items page.
struct MDBListItemsPage: Equatable, Sendable {
    let entries: [MDBListItemEntry]
    let nextCursor: String?
    let hasMore: Bool?
}

enum MDBListUserLists {
    static let host = "api.mdblist.com"
    /// Device-local setting on every platform: the MDBList list ids the viewer chose to show, as a JSON array.
    static let shownListsKey = "vortx.mdblist.shownLists"
    /// The number of chosen lists that can make paged requests in one refresh.
    static let maxShownLists = 10
    /// Titles read per list, matching the paste a list import cap.
    static let itemCap = 150
    /// Pages read per list before giving up, whatever the cursors say.
    static let maxPages = 10
    /// The API's own per page ceiling for `limit`.
    static let maxPageLimit = 1000
    static let maxResponseBytes = 4 * 1024 * 1024
    static let rowIDPrefix = "imported:mdblist:list:"

    static let kidsMessage = "MDBList lists are not shown on Kids profiles."
    static let noListsMessage = "Your MDBList account has no lists yet. Lists you make on MDBList show up here."

    static func rowID(forList id: Int) -> String { "\(rowIDPrefix)\(id)" }

    // MARK: URLs (the key only ever goes to the MDBList API)

    /// True only for `https://api.mdblist.com` with no user info and the default port.
    static func isMDBListAPI(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https"
            && url.host?.lowercased() == host
            && url.user == nil && url.password == nil
            && (url.port == nil || url.port == 443)
    }

    static func myListsURL(key: String) -> URL? {
        apiURL(path: "/lists/user", query: [URLQueryItem(name: "apikey", value: key)])
    }

    static func itemsURL(listID: Int, key: String, limit: Int, cursor: String?) -> URL? {
        guard listID > 0 else { return nil }
        var query = [URLQueryItem(name: "apikey", value: key), URLQueryItem(name: "limit", value: String(limit))]
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        return apiURL(path: "/lists/\(listID)/items", query: query)
    }

    private static func apiURL(path: String, query: [URLQueryItem]) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        components.queryItems = query
        // URLComponents leaves "+" alone in a query value, which a server reads as a space.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url, isMDBListAPI(url) else { return nil }
        return url
    }

    /// A trimmed key, or a failure that keeps a missing or obviously broken key off the network.
    static func usableKey(_ raw: String?) -> Result<String, MDBListFailure> {
        let key = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return .failure(.missingKey) }
        let broken = key.count > 512 || key.unicodeScalars.contains {
            CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
        }
        return broken ? .failure(.invalidKey) : .success(key)
    }

    // MARK: Network

    static func fetchMyLists(key rawKey: String, transport: any MDBListTransport) async -> Result<MDBListMyLists, MDBListFailure> {
        let key: String
        switch usableKey(rawKey) {
        case .success(let usable): key = usable
        case .failure(let failure): return .failure(failure)
        }
        guard let url = myListsURL(key: key) else { return .failure(.invalidKey) }
        let response: MDBListHTTPResponse
        do { response = try await transport.get(url) } catch { return .failure(.network) }
        if let failure = failure(for: response) { return .failure(failure) }
        guard let lists = parseMyLists(response.body) else { return .failure(.badResponse) }
        return .success(MDBListMyLists(lists: lists, quota: quota(from: response)))
    }

    /// Report a failed cursor alongside any usable earlier titles. A refused key or list invalidates them.
    static func fetchItems(listID: Int, key rawKey: String, cap: Int,
                           transport: any MDBListTransport,
                           isSelected: @MainActor @Sendable () -> Bool = { true }) async -> Result<MDBListItemsResult, MDBListFailure> {
        let key: String
        switch usableKey(rawKey) {
        case .success(let usable): key = usable
        case .failure(let failure): return .failure(failure)
        }
        let cap = max(cap, 1)
        let limit = min(cap, maxPageLimit)
        var entries: [MDBListItemEntry] = []
        var cursor: String?
        var seenCursors = Set<String>()
        var quota: MDBListQuota?
        var requests = 0
        var partialFailure: MDBListFailure?
        while requests < maxPages {
            guard !Task.isCancelled, await isSelected() else { return .failure(.network) }
            guard let url = itemsURL(listID: listID, key: key, limit: limit, cursor: cursor) else {
                return .failure(.badResponse)
            }
            let response: MDBListHTTPResponse
            do { response = try await transport.get(url) } catch {
                if entries.isEmpty { return .failure(.network) }
                partialFailure = .network
                break
            }
            requests += 1
            quota = self.quota(from: response) ?? quota
            if let failure = failure(for: response) {
                if failure == .invalidKey || failure == .forbidden { return .failure(failure) }
                if entries.isEmpty { return .failure(quota?.remaining == 0 ? .dailyLimit : failure) }
                partialFailure = failure
                break
            }
            guard let page = parseItemsPage(response.body, headers: response) else {
                if entries.isEmpty { return .failure(quota?.remaining == 0 ? .dailyLimit : .badResponse) }
                partialFailure = .badResponse
                break
            }
            entries += page.entries
            if entries.count >= cap || page.hasMore == false { break }
            if page.nextCursor == nil && page.hasMore != true { break }
            if quota?.remaining == 0 {
                partialFailure = .dailyLimit
                break
            }
            guard let next = page.nextCursor, seenCursors.insert(next).inserted, requests < maxPages else {
                partialFailure = .badResponse
                break
            }
            cursor = next
        }
        return .success(MDBListItemsResult(entries: Array(entries.prefix(cap)), quota: quota,
                                           requestCount: requests, partialFailure: partialFailure))
    }

    // MARK: Classification

    /// Nil for a success, else the failure the status (and the `error` text) describes. Redirects are never
    /// followed, so a 3xx lands here as unavailable and the key never reaches another host.
    static func failure(for response: MDBListHTTPResponse) -> MDBListFailure? {
        switch response.status {
        case 200..<300: return nil
        case 401: return .invalidKey
        case 403: return .forbidden
        case 429:
            // The daily and five minute limits share a status. The error text tells them apart, and the daily
            // quota header reads 0 only when the day is used up; the reset header rides on every answer.
            let text = (errorText(response.body) ?? "").lowercased()
            let dailyQuotaSpent = response.header("X-RateLimit-Remaining").flatMap(headerInt) == 0
            if text.contains("daily") || dailyQuotaSpent { return .dailyLimit }
            return .rateLimited
        default: return .unavailable
        }
    }

    private static func errorText(_ body: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: body)).flatMap { ($0 as? [String: Any])?["error"] as? String }
    }

    static func quota(from response: MDBListHTTPResponse) -> MDBListQuota? {
        guard let remaining = response.header("X-RateLimit-Remaining").flatMap(headerInt) else { return nil }
        return MDBListQuota(limit: response.header("X-RateLimit-Limit").flatMap(headerInt),
                            remaining: remaining,
                            resetEpochSeconds: response.header("X-RateLimit-Reset").flatMap(headerInt))
    }

    private static func headerInt(_ raw: String) -> Int? {
        Int(raw.trimmingCharacters(in: .whitespaces)).flatMap { $0 >= 0 ? $0 : nil }
    }

    // MARK: Parsing

    /// Nil when the body is not a JSON array (MDBList answered with something else).
    static func parseMyLists(_ data: Data) -> [MDBListUserList]? {
        guard data.count <= maxResponseBytes,
              let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return nil }
        var seen = Set<Int>()
        return array.compactMap { element -> MDBListUserList? in
            guard let object = element as? [String: Any],
                  let id = integer(object["id"]), id > 0, seen.insert(id).inserted else { return nil }
            let name = (object["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let owner = (object["user_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return MDBListUserList(
                id: id,
                name: name,
                slug: (object["slug"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                itemCount: max(integer(object["items"]) ?? 0, 0),
                isPrivate: boolean(object["private"]) ?? true,
                owner: owner?.isEmpty == false ? owner : nil
            )
        }
    }

    /// One list items page: `{ movies, shows, pagination }`, or a flat array when MDBList unifies the list.
    /// Adult titles, seasons and episodes are left out; titles keep the list's rank order.
    static func parseItemsPage(_ data: Data, headers: MDBListHTTPResponse? = nil) -> MDBListItemsPage? {
        guard data.count <= maxResponseBytes, let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        var ranked: [(rank: Int, order: Int, entry: MDBListItemEntry)] = []
        var order = 0
        func collect(_ value: Any?, defaultSeries: Bool) {
            for element in value as? [Any] ?? [] {
                defer { order += 1 }
                guard let object = element as? [String: Any],
                      let entry = entry(object, defaultSeries: defaultSeries) else { continue }
                ranked.append((integer(object["rank"]) ?? Int.max, order, entry))
            }
        }
        var nextCursor: String?
        var hasMore: Bool?
        if let array = json as? [Any] {
            collect(array, defaultSeries: false)
        } else if let object = json as? [String: Any] {
            guard object["movies"] != nil || object["shows"] != nil || object["items"] != nil else { return nil }
            collect(object["movies"], defaultSeries: false)
            collect(object["shows"], defaultSeries: true)
            collect(object["items"], defaultSeries: false)
            let pagination = object["pagination"] as? [String: Any]
            nextCursor = nonEmpty(pagination?["next_cursor"]) ?? nonEmpty(object["next_cursor"])
            hasMore = boolean(pagination?["has_more"])
        } else {
            return nil
        }
        nextCursor = nextCursor ?? nonEmpty(headers?.header("X-Next-Cursor"))
        if hasMore == nil, let header = headers?.header("X-Has-More")?.lowercased() {
            hasMore = header == "true" || header == "1"
        }
        let entries = ranked.sorted { ($0.rank, $0.order) < ($1.rank, $1.order) }.map(\.entry)
        return MDBListItemsPage(entries: entries, nextCursor: nextCursor, hasMore: hasMore)
    }

    private static func entry(_ object: [String: Any], defaultSeries: Bool) -> MDBListItemEntry? {
        if boolean(object["adult"]) == true { return nil }
        let mediaType = (object["mediatype"] as? String)?.lowercased()
        let isSeries: Bool
        switch mediaType {
        case nil, "": isSeries = defaultSeries
        case "movie": isSeries = false
        case "show": isSeries = true
        default: return nil   // seasons and episodes are not titles a row can open
        }
        let ids = object["ids"] as? [String: Any]
        let imdb = normalizedTT(object["imdb_id"] as? String) ?? normalizedTT(ids?["imdb"] as? String)
        let tmdb = (integer(ids?["tmdb"]) ?? integer(object["id"])).flatMap { $0 > 0 ? $0 : nil }
        let title = nonEmpty(object["title"])
        guard imdb != nil || tmdb != nil || title != nil else { return nil }
        return MDBListItemEntry(imdbID: imdb, tmdbID: tmdb, isSeries: isSeries, title: title,
                                year: integer(object["release_year"]))
    }

    /// "tt" followed by digits, or nil.
    static func normalizedTT(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), raw.hasPrefix("tt") else { return nil }
        let digits = raw.dropFirst(2)
        return !digits.isEmpty && digits.allSatisfy(\.isASCII) && digits.allSatisfy(\.isNumber) ? raw : nil
    }

    static func isSafeSegment(_ segment: String) -> Bool {
        !segment.isEmpty && segment.count <= 120 && segment.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" || $0 == "_" || $0 == "."
        } && segment != "." && segment != ".."
    }

    /// An integral JSON number (or numeric string), never a boolean.
    private static func integer(_ any: Any?) -> Int? {
        if let number = any as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let value = number.doubleValue
            guard value.isFinite, value.rounded() == value, abs(value) < 9_007_199_254_740_992 else { return nil }
            return Int(value)
        }
        if let text = any as? String { return Int(text.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    /// A JSON boolean, or 0 and 1 as MDBList sometimes sends flags.
    private static func boolean(_ any: Any?) -> Bool? {
        guard let number = any as? NSNumber else { return nil }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue }
        switch number.intValue {
        case 0: return false
        case 1: return true
        default: return nil
        }
    }

    private static func nonEmpty(_ any: Any?) -> String? {
        guard let text = (any as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    // MARK: Selection (device-local, `shownListsKey`)

    /// The stored choice: a JSON array of positive list ids, first occurrence kept, anything else ignored.
    static func decodeShownLists(_ raw: String?) -> [Int] {
        guard let data = raw?.data(using: .utf8),
              let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return [] }
        var seen = Set<Int>()
        return array.compactMap { element in
            guard let id = (element is String) ? nil : integer(element), id > 0, seen.insert(id).inserted else { return nil }
            return id
        }
    }

    static func encodeShownLists(_ ids: [Int]) -> String {
        var seen = Set<Int>()
        let unique = ids.filter { $0 > 0 && seen.insert($0).inserted }
        return "[" + unique.map(String.init).joined(separator: ",") + "]"
    }

    static func viewerScope(account: String, profile: UUID) -> String {
        SHA256.hash(data: Data("viewer:\(account):\(profile.uuidString)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The device-local map contains account/profile scopes and list IDs. No provider credential is stored here.
    static func choices(_ raw: String?, viewer: String?) -> [Int] {
        guard let viewer, let raw else { return [] }
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).first == "[" { return decodeShownLists(raw) }
        let scopes = try? JSONDecoder().decode([String: [Int]].self, from: Data(raw.utf8))
        return Array((scopes?[viewer] ?? []).prefix(maxShownLists))
    }

    static func updatingChoices(_ raw: String?, viewer: String, ids: [Int]) -> String {
        var scopes = (try? JSONDecoder().decode([String: [Int]].self, from: Data((raw ?? "").utf8))) ?? [:]
        scopes[viewer] = ids.isEmpty ? nil : ids
        guard !scopes.isEmpty, let data = try? JSONEncoder().encode(scopes) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }

    /// The lists to show: chosen ones this key can still see, in the viewer's MDBList order, capped. A list
    /// id chosen under another account's key never matches, so one account's choice cannot read another's.
    static func effectiveShown(stored: [Int], available: [Int]) -> [Int] {
        let chosen = Set(stored)
        var seen = Set<Int>()
        return Array(available.filter { chosen.contains($0) && seen.insert($0).inserted }.prefix(maxShownLists))
    }

    // MARK: Copy

    static func quotaText(_ quota: MDBListQuota) -> String {
        if let limit = quota.limit { return "\(quota.remaining) of \(limit) MDBList requests left today" }
        return quota.remaining == 1 ? "1 MDBList request left today" : "\(quota.remaining) MDBList requests left today"
    }

    static func itemCountText(_ count: Int) -> String {
        if count == 1 { return "1 title" }
        if count > itemCap { return "\(count) titles, the first \(itemCap) show here" }
        return "\(count) titles"
    }

    // MARK: Refresh rules (shared with Android through the fixture)

    /// Rows are read again by themselves at most this often. Refresh lists is never held back.
    static let refreshInterval: TimeInterval = 30 * 60

    /// What a key or profile change does. Syncs, key edits and profile switches fire often with the same key,
    /// and the viewer's MDBList requests are a small daily allowance shared with ratings, so only a real change
    /// of key (or a Kids profile) drops rows, and only a change with something to show (a chosen list or the
    /// open picker) sends a request. `previous` and `current` are key fingerprints, nil without a usable key.
    static func credentialChange(previous: String?, current: String?, isKids: Bool, hasShownLists: Bool,
                                 pickerOpen: Bool) -> MDBListCredentialChange {
        if isKids { return MDBListCredentialChange(dropRows: true, reload: false) }
        let changed = previous != current
        return MDBListCredentialChange(dropRows: changed, reload: changed && (hasShownLists || pickerOpen))
    }

    /// Whether chosen rows may be read again without the viewer asking. A clock moved backwards counts as stale.
    static func shouldAutoRefresh(lastRefresh: Date?, now: Date, hasShownLists: Bool) -> Bool {
        guard hasShownLists else { return false }
        guard let lastRefresh else { return true }
        let elapsed = now.timeIntervalSince(lastRefresh)
        return elapsed < 0 || elapsed >= refreshInterval
    }

    // MARK: Key fingerprint (memory only)

    /// A short digest that tells keys apart in memory, so rows read with one key are dropped the moment the
    /// key changes. Never persisted and never sent anywhere.
    static func keyFingerprint(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Production transport

/// Fetches from the MDBList API only: an ephemeral session (no cookies, no cache), JSON requested, redirects
/// refused so the key in the query can never follow a redirect to another host, and a response size cap.
struct MDBListURLSessionTransport: MDBListTransport {
    func get(_ url: URL) async throws -> MDBListHTTPResponse {
        guard MDBListUserLists.isMDBListAPI(url) else { throw URLError(.unsupportedURL) }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request, delegate: MDBListRedirectRefusal.shared)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        var headers: [String: String] = [:]
        for (name, value) in http.allHeaderFields {
            if let name = name as? String, let value = value as? String { headers[name] = value }
        }
        return MDBListHTTPResponse(status: http.statusCode, headers: headers, body: data)
    }
}

/// Refuses every redirect, so the task ends on the 3xx and `failure(for:)` reports it.
final class MDBListRedirectRefusal: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = MDBListRedirectRefusal()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}

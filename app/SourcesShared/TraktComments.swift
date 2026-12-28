import Foundation

/// Only a resolved IMDb identity and an optional complete episode address leave the detail page.
struct TraktCommentTarget: Equatable, Sendable {
    private let path: String
    let season: Int?
    let episode: Int?

    init?(catalogID: String, type: String, defaultVideoID: String? = nil, videoID: String? = nil,
          season: Int? = nil, episode: Int? = nil, videos: [CoreVideo]? = nil) {
        let series = type == "series"
        guard series || type == "movie", !catalogID.isEmpty,
              [catalogID, defaultVideoID, videoID].compactMap({ $0 }).allSatisfy({ raw in
                  !raw.isEmpty && raw.utf8.count <= SourceIndexIdentity.maxIdentityInputBytes &&
                      !raw.contains(where: { $0.isWhitespace }) && !raw.contains("/")
              }) else { return nil }
        if let videoID {
            guard series, let videos, videoID != catalogID, let season, let episode,
                  (0...9999).contains(season), (1...99999).contains(episode),
                  !videoID.hasPrefix("tt") || videoID.drop(while: { $0 != ":" }) == ":\(season):\(episode)"
            else { return nil }
            var matched = false
            for row in videos where row.id == videoID || (row.season == season && row.episode == episode) {
                guard !matched, row.id == videoID, row.season == season, row.episode == episode,
                      row.labelScope.allows(catalogID) else { return nil }
                matched = true
            }
            guard matched else { return nil }
        } else if season != nil || episode != nil { return nil }

        // The shared resolver accepts four-digit episode numbers. Here only the validated
        // head participates in agreement, including for a five-digit episode.
        let selected = videoID?.hasPrefix("tt") == true ? videoID.map { String($0.prefix { $0 != ":" }) } : videoID
        let roles = SourceIndexIdentity.Roles(catalogID: catalogID, defaultVideoID: defaultVideoID,
                                              currentVideoID: selected, kind: series ? .series : .movie)
        guard let id = SourceIndexIdentity.resolve(roles).titleID,
              (9...12).contains(id.utf8.count), id.dropFirst(2).contains(where: { $0 != "0" }),
              !catalogID.hasPrefix("tt") || catalogID == id else { return nil }
        if let selected, selected.hasPrefix("tt"), selected != id { return nil }
        if let hint = defaultVideoID, hint.hasPrefix("tt"),
           SourceIndexIdentity.imdbTitleID(hint) != id || (!series && hint != id) { return nil }

        var path = (series ? "shows/" : "movies/") + id
        if let season, let episode { path += "/seasons/\(season)/episodes/\(episode)" }
        self.path = path
        self.season = season
        self.episode = episode
    }

    static func configured(_ key: String) -> Bool {
        (1...128).contains(key.utf8.count) && key.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    func request(clientID: String, query: TraktCommentReader.Request) throws -> URLRequest {
        guard Self.configured(clientID), (1...TraktCommentPage.maxPage).contains(query.page),
              let url = URL(string: "https://api.trakt.tv/\(path)/comments/\(query.sort.rawValue)?page=\(query.page)&limit=\(TraktCommentPage.limit)")
        else { throw TraktCommentClient.Failure.unavailable }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(clientID, forHTTPHeaderField: "trakt-api-key")
        request.setValue("2", forHTTPHeaderField: "trakt-api-version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }
}

struct TraktCommentPage: Sendable {
    static let maxPage = 1000
    static let limit = 10
    let rows: [Row]
    let pageCount: Int?
    let hasNext: Bool

    struct Row: Decodable, Identifiable, Sendable {
        let id: Int64
        let author: String?
        let createdAt: Date?
        let likes: Int?
        let spoiler: Bool
        let review: Bool
        fileprivate let body: String

        private enum Key: String, CodingKey { case id, comment, user, created_at, likes, spoiler, review }
        private struct Author: Decodable { let username: String? }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            id = try fields.decode(Int64.self, forKey: .id)
            let raw = try fields.decode(String.self, forKey: .comment)
            guard id > 0, raw.unicodeScalars.count <= 16_000 else { throw TraktCommentClient.Failure.invalid }
            let text = Self.clean(raw)
            guard !text.isEmpty else { throw TraktCommentClient.Failure.invalid }
            body = text
            // https://developer.trakt.tv/docs/about-comments
            // A partial, malformed or mixed-case inline tag also warrants a spoiler warning.
            spoiler = (try? fields.decode(Bool.self, forKey: .spoiler)) != false ||
                text.range(of: "spoiler", options: .caseInsensitive) != nil || text.contains("||") || text.contains(">!")
            review = (try? fields.decode(Bool.self, forKey: .review)) == true
            if let name = try? fields.decode(Author.self, forKey: .user).username,
               name.unicodeScalars.count <= 80, !name.contains(where: \.isNewline), !Self.clean(name).isEmpty {
                author = Self.clean(name)
            } else { author = nil }
            likes = (try? fields.decode(Int.self, forKey: .likes)).flatMap { (0...Int(Int32.max)).contains($0) ? $0 : nil }
            if let stamp = try? fields.decode(String.self, forKey: .created_at), stamp.utf8.count <= 40 {
                let format = ISO8601DateFormatter()
                format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                createdAt = format.date(from: stamp) ?? ISO8601DateFormatter().date(from: stamp)
            } else { createdAt = nil }
        }

        private static func clean(_ value: String) -> String {
            String(value.unicodeScalars.filter { scalar in
                scalar == "\n" || (!CharacterSet.controlCharacters.contains(scalar) && !scalar.properties.isBidiControl)
            }).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private struct Rows: Decodable {
        var values: [Row] = []
        init(from decoder: Decoder) throws {
            var array = try decoder.unkeyedContainer()
            while !array.isAtEnd {
                guard values.count < TraktCommentPage.limit else { throw TraktCommentClient.Failure.invalid }
                values.append(try array.decode(Row.self))
            }
        }
    }

    // https://developer.trakt.tv/docs/pagination
    init(data: Data, response: HTTPURLResponse, page: Int) throws {
        func header(_ name: String) throws -> Int? {
            guard let value = response.value(forHTTPHeaderField: "X-Pagination-" + name) else { return nil }
            guard !value.isEmpty, value.utf8.count <= 10, value.utf8.allSatisfy({ (48...57).contains($0) }),
                  let number = Int(value) else { throw TraktCommentClient.Failure.invalid }
            return number
        }
        let effective = try header("Limit") ?? Self.limit
        let total = try header("Page-Count")
        guard try (header("Page") ?? page) == page, (1...Self.limit).contains(effective),
              let decoded = try? JSONDecoder().decode(Rows.self, from: data).values,
              decoded.count <= effective, Set(decoded.map(\.id)).count == decoded.count,
              decoded.isEmpty || (total ?? page) >= page else { throw TraktCommentClient.Failure.invalid }
        rows = decoded
        pageCount = total.flatMap { (page...Self.maxPage).contains($0) ? $0 : nil }
        hasNext = page < Self.maxPage && !decoded.isEmpty && (total.map { page < $0 } ?? (decoded.count == effective))
    }
}

/// Closing, retrying or changing sort gives the next result a distinct identity, even on the same page.
struct TraktCommentReader {
    enum Sort: String, CaseIterable, Sendable { case likes, newest, oldest }
    struct Request: Equatable, Sendable {
        let sort: Sort
        let page: Int
        let id = UUID()
    }
    private(set) var request = Request(sort: .likes, page: 1)
    private(set) var page: TraktCommentPage?
    private(set) var failure: TraktCommentClient.Failure?
    var pending: Bool { !retired && page == nil && failure == nil }
    private var retired = false
    private var revealed: Int64?

    mutating func complete(_ result: Result<TraktCommentPage, TraktCommentClient.Failure>, for expected: Request) {
        guard pending, expected == request else { return }
        switch result {
        case .success(let value): page = value
        case .failure(let error): failure = error
        }
    }

    mutating func toggle(_ id: Int64, for expected: Request) {
        guard expected == request, page?.rows.contains(where: { $0.id == id }) == true else { return }
        revealed = id == revealed ? nil : id
    }

    func text(for id: Int64) -> String? {
        guard revealed == id else { return nil }
        return page?.rows.first(where: { $0.id == id })?.body
    }

    mutating func choose(_ sort: Sort) {
        guard request.sort != sort else { return }
        start(sort, 1)
    }

    mutating func move(_ delta: Int) {
        guard (delta == 1 && page?.hasNext == true) || (delta == -1 && request.page > 1) else { return }
        start(request.sort, request.page + delta)
    }

    mutating func retry() {
        if failure != nil { start(request.sort, request.page) }
    }

    private mutating func start(_ sort: Sort, _ page: Int) {
        guard !retired else { return }
        self = Self()
        request = Request(sort: sort, page: page)
    }

    mutating func retire() { self = Self(); retired = true }

    /// Long, unbroken text needs intermediate TV focus stops. Keep words together where possible.
    static func passages(_ text: String) -> [String] {
        var remaining = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")[...]
        var parts: [String] = []
        while !remaining.isEmpty {
            let prefix = remaining.prefix(200)
            let split = prefix.endIndex == remaining.endIndex ? prefix.endIndex :
                prefix.suffix(80).lastIndex(of: " ") ?? prefix.endIndex
            parts.append(String(remaining[..<split]))
            remaining = remaining[split...].drop(while: \.isWhitespace)
        }
        return parts
    }
}

/// One ephemeral, bounded GET per explicit reader action. The only cross-reader state is a 429 cooldown.
actor TraktCommentClient {
    enum Failure: Error, Equatable { case unavailable, invalid, notFound, limited(Date) }
    static let shared = TraktCommentClient()
    private var retryAfter: Date?
    private let protocolClass: URLProtocol.Type?
    init(protocolClass: URLProtocol.Type? = nil) { self.protocolClass = protocolClass }

    func page(target: TraktCommentTarget, clientID: String, query: TraktCommentReader.Request,
              current: @MainActor @Sendable () -> Bool) async throws -> TraktCommentPage {
        let request = try target.request(clientID: clientID, query: query)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 25
        if let protocolClass { configuration.protocolClasses = [protocolClass] }
        let session = URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        do {
            guard await current(), !Task.isCancelled else { throw CancellationError() }
            if let retryAfter, retryAfter > Date() { throw Failure.limited(retryAfter) }
            let (bytes, response) = try await session.bytes(for: request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse, http.url == request.url else { throw Failure.invalid }
            if http.statusCode == 429 {
                let delay = Self.retryDate(http.value(forHTTPHeaderField: "Retry-After"))
                let until = max(delay, retryAfter ?? delay)
                retryAfter = until
                throw Failure.limited(until)
            }
            guard http.statusCode != 404 else { throw Failure.notFound }
            guard http.statusCode == 200 else { throw Failure.unavailable }
            guard http.mimeType?.lowercased() == "application/json",
                  var body = SourceIndexContract.BoundedBodyAccumulator(
                    contentLength: http.value(forHTTPHeaderField: "Content-Length"), maximumBytes: 512 * 1024
                  ) else { throw Failure.invalid }
            for try await byte in bytes {
                if body.data.count & 4095 == 0 { try Task.checkCancellation() }
                guard body.append(byte) else { throw Failure.invalid }
            }
            try Task.checkCancellation()
            let result = try TraktCommentPage(data: body.data, response: http, page: query.page)
            guard await current(), !Task.isCancelled else { throw CancellationError() }
            return result
        } catch is CancellationError { throw CancellationError() }
        catch let failure as Failure { throw failure }
        catch {
            if Task.isCancelled { throw CancellationError() }
            throw Failure.unavailable
        }
    }

    private static func retryDate(_ value: String?) -> Date {
        let now = Date()
        guard let value, value.utf8.count <= 64 else { return now.addingTimeInterval(60) }
        if let seconds = Int(value), seconds > 0 {
            return now.addingTimeInterval(TimeInterval(min(seconds, Int(Int32.max))))
        }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard let until = format.date(from: value), until > now else { return now.addingTimeInterval(60) }
        return until
    }

    private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let trust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            completionHandler(trust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
        }
    }
}

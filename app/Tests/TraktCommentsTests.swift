import Foundation
import os

/// All requests terminate inside the fixture, including any unexpected redirect.
private final class CommentsFixture: URLProtocol, @unchecked Sendable {
    struct Fixture: Sendable {
        var requests: [URLRequest] = []
        var status = 200
        var headers = ["Content-Type": "application/json"]
        var data = Data("[]".utf8)
        var replacementURL: URL?
        var waiting = false
        var stopped = false
    }
    static let state = OSAllocatedUnfairLock(initialState: Fixture())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let fixture = Self.state.withLock { $0.requests.append(request); return $0 }
        if fixture.waiting { return }
        let url = fixture.replacementURL ?? request.url!
        let response = HTTPURLResponse(url: url, statusCode: fixture.status, httpVersion: "HTTP/1.1",
                                       headerFields: fixture.headers)!
        if fixture.status == 307 && fixture.requests.count == 1 {
            var redirect = request
            redirect.url = URL(string: "https://other.example/should-never-load")
            client?.urlProtocol(self, wasRedirectedTo: redirect, redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: fixture.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { Self.state.withLock { $0.stopped = true } }
}

@main @MainActor
enum TraktCommentsTests {
    private static var passed = 0
    private static func check(_ value: Bool, _ name: String) {
        guard value else { print("FAIL", name); exit(1) }
        passed += 1
    }

    static func main() async throws {
        typealias Target = TraktCommentTarget
        typealias Query = TraktCommentReader.Request
        typealias Failure = TraktCommentClient.Failure
        let imdb = "tt1234567"
        let movie = Target(catalogID: imdb, type: "movie")!
        let series = Target(catalogID: imdb, type: "series")!
        func video(_ id: String, _ season: Int, _ number: Int) -> CoreVideo {
            CoreVideo(id: id, title: nil, released: nil, overview: nil, thumbnail: nil, season: season, episode: number)
        }
        let shown = video(imdb + ":0:3", 0, 3)
        let episode = Target(catalogID: imdb, type: "series", videoID: imdb + ":0:3", season: 0, episode: 3, videos: [shown])!
        let clientID = "synthetic-public-id"
        let client = TraktCommentClient(protocolClass: CommentsFixture.self)
        let query = Query(sort: .likes, page: 1)
        for (target, expected) in [(movie, "movies/" + imdb), (series, "shows/" + imdb),
                                   (episode, "shows/" + imdb + "/seasons/0/episodes/3")] {
            for sort in TraktCommentReader.Sort.allCases {
                let request = try target.request(clientID: clientID, query: Query(sort: sort, page: 2))
                check(request.url?.absoluteString == "https://api.trakt.tv/\(expected)/comments/\(sort.rawValue)?page=2&limit=10",
                      "fixed address with explicit order and page")
                check(request.httpMethod == "GET" && request.httpBody == nil && !request.httpShouldHandleCookies,
                      "read only, cookieless")
                check(request.value(forHTTPHeaderField: "trakt-api-key") == clientID &&
                      request.value(forHTTPHeaderField: "trakt-api-version") == "2" &&
                      request.value(forHTTPHeaderField: "Content-Type") == "application/json" &&
                      request.value(forHTTPHeaderField: "Authorization") == nil, "only public configuration")
            }
        }
        for value in ["", "tt123", "tt0000000", "tt12345678901", "tt1234567:2:4", "../tt1234567",
                      "tt1234567/", "tt1234567\n", "tt123456７", "tt1234567?x", "tt1234567#"] {
            check(Target(catalogID: value, type: "movie") == nil, "invalid title \(value.debugDescription)")
        }
        check(Target(catalogID: imdb, type: "live") == nil, "live pages excluded")
        check(Target(catalogID: imdb, type: "movie", videoID: "v", season: 1, episode: 2) == nil, "no movie coordinates")
        check(Target(catalogID: imdb, type: "series", videoID: "v") == nil, "ambiguous episodes never fall back to show")
        check(Target(catalogID: imdb, type: "series", season: 1, episode: 2) == nil, "selected video required")
        check(Target(catalogID: imdb, type: "series", defaultVideoID: "tt1111111:1:1") == nil, "disagreeing roles")
        check(Target(catalogID: imdb, type: "series", videoID: imdb + ":1:2", season: 1, episode: 1, videos: [video(imdb + ":1:2", 1, 1)]) == nil, "coordinate mismatch")
        check(Target(catalogID: "tmdb:42", type: "series", videoID: imdb + ":0:3", season: 0, episode: 3, videos: [shown]) == episode,
              "episode-only IMDb evidence")
        let foreign = try JSONDecoder().decode(CoreVideo.self, from: Data(
            #"{"id":"v","season":1,"episode":1,"seriesId":"other"}"#.utf8))
        let vetoed = try JSONDecoder().decode(CoreVideo.self, from: Data(
            #"{"id":"v","season":1,"episode":1,"behaviorHints":{"scheduled":true}}"#.utf8))
        let exact = video("v", 1, 1)
        for rows in [[], [foreign], [vetoed], [exact, exact], [exact, video("v", 1, 2)],
                     [exact, video("alt", 1, 1)], [video("alt", 1, 1)]] {
            check(Target(catalogID: imdb, type: "series", videoID: "v", season: 1, episode: 1, videos: rows) == nil,
                  "episode must have exactly one admitted parent, ID and coordinate")
        }
        check(Target(catalogID: imdb, type: "series", videoID: "v", season: 1, episode: 1, videos: [exact]) != nil,
              "one eligible opaque episode ID")
        check(Target(catalogID: imdb, type: "series", videoID: imdb, season: 1, episode: 1, videos: [video(imdb, 1, 1)]) == nil,
              "a title ID cannot stand in for an episode ID")
        let passage = String(repeating: "A long review.\n", count: 400) + String(repeating: "x", count: 440)
        let segments = TraktCommentReader.passages(passage)
        check(segments.count > 5 && segments.allSatisfy { $0.count <= 200 }, "individually reachable TV passages")
        check(segments.joined().filter { !$0.isWhitespace } == passage.filter { !$0.isWhitespace }, "long review preserved")
        for (s, e) in [(-1, 1), (10_000, 1), (1, 0), (1, 100_000)] {
            check(Target(catalogID: imdb, type: "series", videoID: "v", season: s, episode: e, videos: [video("v", s, e)]) == nil, "invalid coordinate")
        }
        for (key, page) in [(clientID, 0), (clientID, 1001), ("", 1), ("header\ninjection", 1), ("$(ID)", 1)] {
            check((try? movie.request(clientID: key, query: Query(sort: .newest, page: page))) == nil, "invalid page or key")
        }

        let payload = #"""
        [
          {"id":1,"comment":"[spoiler]Secret[/spoiler]","spoiler":false,"review":true,"user":{"username":"Alex"},"likes":18,"created_at":"2023-07-02T09:00:00.000Z"},
          {"id":2,"comment":"<img src=x> ![x](https://media.example) [visit](app://local)","spoiler":false,"review":false,"user":{"username":"Casey"}},
          {"id":3,"comment":"A plain spoiler.","spoiler":true,"review":false},
          {"id":4,"comment":"[SpOiLeR] Incomplete","spoiler":false},
          {"id":5,"comment":"No flag\u202e\u0000."}
        ]
        """#
        func fixture(status: Int = 200, body: String = "[]", headers: [String: String] = [:],
                     replacementURL: URL? = nil, waiting: Bool = false) {
            CommentsFixture.state.withLock {
                $0 = .init(status: status, headers: ["Content-Type": "application/json"].merging(headers) { _, v in v },
                           data: Data(body.utf8), replacementURL: replacementURL, waiting: waiting)
            }
        }
        func load(_ target: Target = movie, _ request: Query = query, permitted: Bool = true) async throws -> TraktCommentPage {
            try await client.page(target: target, clientID: clientID, query: request, current: { permitted })
        }
        func rejects(_ name: String) async {
            do { _ = try await load(); check(false, name) }
            catch is Failure { check(true, name) }
            catch { check(false, name + " leaked underlying error") }
        }
        fixture(body: payload, headers: ["X-Pagination-Page": "1", "X-Pagination-Page-Count": "2", "X-Pagination-Limit": "5"])
        let page = try await load()
        check(page.rows.count == 5 && page.hasNext && page.pageCount == 2, "page headers control navigation")
        check(page.rows.first?.author == "Alex" && page.rows.first?.likes == 18 &&
              page.rows.first?.createdAt != nil && page.rows.first?.review == true, "real metadata decoded")
        check(page.rows.map(\.spoiler) == [true, false, true, true, true], "top-level, inline, incomplete and unknown spoilers")
        check(CommentsFixture.state.withLock { $0.requests.count == 1 }, "no implicit next page")
        var reader = TraktCommentReader()
        let initial = reader.request
        reader.complete(.success(page), for: initial)
        check(page.rows.allSatisfy { reader.text(for: $0.id) == nil }, "no body is exposed before a choice")
        reader.toggle(1, for: initial)
        check(reader.text(for: 1)?.contains("Secret") == true && reader.text(for: 2) == nil, "reveal only the selected row")
        reader.toggle(1, for: initial)
        check(reader.text(for: 1) == nil, "hide again")
        reader.toggle(2, for: initial)
        check(reader.text(for: 2) == "<img src=x> ![x](https://media.example) [visit](app://local)", "markup remains inert text")
        reader.toggle(5, for: initial)
        check(reader.text(for: 5) == "No flag.", "strip control and bidi overrides")
        reader.move(1)
        check(reader.request.page == 2 && reader.text(for: 2) == nil && reader.page == nil, "no prior content during paging")
        let second = reader.request
        reader.complete(.success(page), for: initial)
        check(reader.page == nil, "stale response cannot replace the next page")
        reader.choose(.newest)
        check(reader.request.page == 1 && reader.request.sort == .newest, "changing sort resets page")
        reader.complete(.failure(.unavailable), for: second)
        check(reader.failure == nil, "stale failures are ignored")
        reader.complete(.success(page), for: reader.request)
        reader.toggle(1, for: initial)
        check(reader.text(for: 1) == nil, "page identity also fences reveal actions")
        reader.retire()
        reader.complete(.success(page), for: reader.request)
        check(reader.page == nil && reader.text(for: 1) == nil, "retired reader rejects every response")

        fixture(body: #"[{"id":11,"comment":">!synthetic ending!<","spoiler":false}]"#)
        check(try await load().rows[0].spoiler, "inline chevron spoilers")
        fixture(headers: ["X-Pagination-Page-Count": "0"])
        let empty = try await load()
        check(empty.rows.isEmpty && !empty.hasNext, "empty response")
        fixture(body: payload, headers: ["X-Pagination-Limit": "5"])
        check(try await load().hasNext, "unknown page count uses the server limit")
        fixture(body: payload, headers: ["X-Pagination-Page-Count": "2000"])
        check(try await !load(movie, Query(sort: .likes, page: 1000)).hasNext, "hard final page")
        fixture(body: payload, headers: ["X-Pagination-Page": "2"])
        await rejects("wrong page")
        fixture(body: payload, headers: ["X-Pagination-Limit": "2"])
        await rejects("response exceeds effective limit")
        fixture(body: "[{},{}]")
        await rejects("invalid row identity")
        fixture(body: #"[{"id":1,"comment":"one"},{"id":1,"comment":"two"}]"#)
        await rejects("ambiguous duplicate identities")
        fixture(body: "[{\"id\":1,\"comment\":\"" + String(repeating: "x", count: 16_001) + "\"}]")
        await rejects("comment scalar bound")
        fixture(body: "[" + (1...11).map { "{\"id\":\($0),\"comment\":\"ok\"}" }.joined(separator: ",") + "]")
        await rejects("bounded number of rows")
        fixture(body: "[{\"id\":1,\"comment\":\"ok\",\"user\":{\"username\":\"" + String(repeating: "x", count: 81) + "\"}}]")
        check(try await load().rows[0].author == nil, "oversized byline is omitted")
        fixture(body: "<html>", headers: ["Content-Type": "text/html"])
        await rejects("HTML response")
        fixture(headers: ["Content-Length": "524289"])
        await rejects("declared limit")
        fixture(body: "[]" + String(repeating: " ", count: 524_287))
        await rejects("actual decoded byte limit")
        fixture(replacementURL: URL(string: "https://api.trakt.tv/shows/tt1234567/comments/newest"))
        await rejects("unexpected response URL")
        fixture(status: 307, headers: ["Location": "https://other.example/should-never-load"])
        await rejects("redirect refused")
        check(CommentsFixture.state.withLock { $0.requests.count == 1 }, "no redirect hop")
        fixture(status: 403)
        await rejects("denied, no credential flow")
        fixture()
        do { _ = try await load(permitted: false); check(false, "stale viewer") }
        catch is CancellationError { check(CommentsFixture.state.withLock { $0.requests.isEmpty }, "no dispatch for stale viewer") }
        fixture(waiting: true)
        let pending = Task { try await load() }
        for _ in 0..<100 where CommentsFixture.state.withLock({ $0.requests.isEmpty }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        pending.cancel()
        do { _ = try await pending.value; check(false, "cancel a pending read") }
        catch is CancellationError { check(true, "cancellation propagates") }
        for _ in 0..<100 where !CommentsFixture.state.withLock({ $0.stopped }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        check(CommentsFixture.state.withLock { $0.stopped }, "cancellation reaches the transport")

        fixture()
        var live = true
        do {
            _ = try await client.page(target: movie, clientID: clientID, query: query) {
                defer { live = false }
                return live
            }
            check(false, "retired viewer must not receive a late result")
        } catch is CancellationError {
            check(CommentsFixture.state.withLock { $0.requests.count == 1 }, "viewer rechecked after dispatch")
        }
        let httpDate = DateFormatter()
        httpDate.locale = Locale(identifier: "en_US_POSIX")
        httpDate.timeZone = TimeZone(secondsFromGMT: 0)
        httpDate.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        for (headers, minimum) in [(["Retry-After": httpDate.string(from: Date().addingTimeInterval(360))], 350),
                                   (["Retry-After": "invalid"], 55), ([:], 55)] {
            fixture(status: 429, headers: headers)
            let isolated = TraktCommentClient(protocolClass: CommentsFixture.self)
            do {
                _ = try await isolated.page(target: movie, clientID: clientID, query: query, current: { true })
                check(false, "rate limit")
            } catch Failure.limited(let until) {
                check(until.timeIntervalSinceNow > Double(minimum), "honour HTTP date or use the fallback delay")
            }
        }
        fixture(status: 429, headers: ["Retry-After": "120"])
        do { _ = try await load(); check(false, "rate limit") }
        catch Failure.limited(let until) { check(until.timeIntervalSinceNow > 115, "respect server cooldown") }
        do { _ = try await load(series); check(false, "shared cooldown") }
        catch Failure.limited { check(CommentsFixture.state.withLock { $0.requests.count == 1 }, "no retries or sort bypass") }
        print("PASS \(passed) public comment request, response, reveal, paging, owner, cancellation and rate limit checks")
    }
}

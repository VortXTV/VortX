import Foundation

// Compile with SourcesShared/Addon.swift. Both network boundaries are inert recorders.
private final class Fixture: @unchecked Sendable {
    static let shared = Fixture()
    private let lock = NSLock()
    private var active = false
    private var requests: [URL] = []
    private var withdrawOnSend = false
    var sent: [URL] { lock.withLock { requests } }
    func allow(_ value: Bool, withdraw: Bool = false) {
        lock.withLock { active = value; withdrawOnSend = withdraw }
    }
    func allows(_ kind: String) -> Bool { lock.withLock { active && kind == "series" } }
    func receive(_ url: URL) -> Data {
        lock.withLock {
            requests.append(url)
            if withdrawOnSend { active = false }
        }
        return Data(#"{"metas":[{"id":"example","name":"Bird","type":"series"},{"id":"excluded","name":"Bird","type":"movie"}]}"#.utf8)
    }
}

enum PlaybackSettings { static let torrentsDisabled = true }
enum TMDBClient {
    static func recommendations(imdbID: String, type: String, current: @escaping @MainActor @Sendable () -> Bool,
                                preview: @escaping @Sendable (String) async -> MetaPreview?) async -> [MetaPreview] { [] }
}
struct CoreBridge {
    static let shared = CoreBridge()
    @MainActor func captureCinemetaSearch() -> (@Sendable (String, String) -> Bool)? {
        { kind, _ in Fixture.shared.allows(kind) }
    }
}
struct URLSession {
    static let shared = URLSession()
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url!
        return (Fixture.shared.receive(url), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}
enum AddonURLGuard {
    enum Context { case xperienceCatalog }
    static func fetch(_ url: URL, context: Context, followRedirects: Bool,
                      permitted: @Sendable () -> Bool) async throws -> (data: Data, finalURL: URL) {
        precondition(!followRedirects && permitted())
        return (Fixture.shared.receive(url), url)
    }
}

@main private enum AddonTitleSearchTests {
    @MainActor static func main() async {
        let fixture = Fixture.shared
        let unavailable = try? await AddonClient().search(type: "movie", query: "bird")
        precondition(unavailable == nil && fixture.sent.isEmpty, "unbound direct title query reached transport")
        _ = await AddonClient.similar(type: "movie", excludingId: "id", genres: ["Drama"], title: "Bird: One")
        precondition(fixture.sent.count == 1 && fixture.sent[0].path.contains("/genre="),
                     "withdrawal must block only the keyword lookup")
        fixture.allow(true)
        let client = AddonClient.forTitleSearch()
        let blocked = try? await client.search(type: "movie", query: "bird")
        let allowed = try? await client.search(type: "series", query: "bird &/x")
        precondition(blocked == nil && allowed?.map(\.id) == ["example"] && fixture.sent.count == 2)
        precondition(fixture.sent.last?.absoluteString.contains("bird%20%26%2Fx") == true)
        fixture.allow(true, withdraw: true)
        let retired = try? await client.search(type: "series", query: "bird")
        let again = try? await client.search(type: "series", query: "bird")
        precondition(retired == nil && again == nil && fixture.sent.count == 3)
        print("PASS direct title lookup requires a current installation, preserving unrelated genre requests")
    }
}

#if !CINEMA_UI_SMOKE_RENDERER
import Foundation

/// One live source and its current playlist children. The local player can
/// request only these resources. Upstream headers, cookies and redirects are
/// never propagated to it, and no provider URL is stored or given to AVPlayer.
actor LiveMultiviewMedia {
    typealias Current = @Sendable () async -> Bool
    typealias Read = @Sendable (PinnedHTTPClient.Request, Int, @escaping Current) async throws -> PinnedHTTPClient.Response
    typealias Restrict = @Sendable (Int) async -> Bool
    private let root: URL
    private let current: Current
    private let refused: @Sendable () async -> Void
    private let read: Read
    private var variants: Set<URL> = []
    private var segments: [URL: Set<URL>] = [:]
    private var pending: [URL: Task<PinnedHTTPClient.Response, Error>] = [:]
    private var stopped = false
    private(set) var verified = false

    init(root: URL, current: @escaping Current, restrict: @escaping Restrict,
         supplied: CoreMeta.LiveAllowance = .init(), refused: @escaping @Sendable () async -> Void = {}, read: Read? = nil) {
        self.root = root
        self.current = current
        self.refused = refused
        self.read = { request, maximum, current in
            if let read {
                let response = try await read(request, maximum, current)
                guard !Task.isCancelled, await current() else { throw CancellationError() }
                try await Self.admit(.init(statusCode: response.statusCode, headers: response.headers),
                                     restrict: restrict, supplied: supplied)
                return response
            }
            return try await Self.fetch(request, maximum: maximum, current: current, restrict: restrict, supplied: supplied)
        }
    }

    func stop() {
        stopped = true
        for task in pending.values { task.cancel() }
        variants.removeAll()
        segments.removeAll()
        verified = false
    }

    func load(_ request: PinnedHTTPClient.Request) async throws -> PinnedHTTPClient.Response {
        let url = request.url
        guard !Task.isCancelled, await current(), request.method == "GET" || request.method == "HEAD",
              admits(url) else { throw CancellationError() }
        let document = url == root || variants.contains(url)
        if request.method == "HEAD" {
            let mime = document ? "application/vnd.apple.mpegurl" : "video/mp2t"
            return .init(statusCode: 200, headers: ["content-type": mime, "cache-control": "no-store"], body: Data())
        }
        guard pending.count < 3, pending[url] == nil else { throw CancellationError() }
        let maximum = document ? LiveMultiviewDirect.maximumDocument : LiveMultiviewDirect.maximumSegment
        let request = Task { [read, current] in try await read(.init(url: url), maximum, current) }
        pending[url] = request
        defer { pending[url] = nil }
        do {
            let response = try await withTaskCancellationHandler {
                try await request.value
            } onCancel: { request.cancel() }
            guard !Task.isCancelled, await current(), admits(url) else { throw CancellationError() }
            let accepted = try validate(response, at: url, document: document, maximum: maximum)
            guard !Task.isCancelled, await current(), admits(url) else { throw CancellationError() }
            return accepted
        } catch {
            guard !Task.isCancelled, !(error is CancellationError),
                  (error as? PinnedHTTPClient.Failure) != .cancelled, admits(url) else { throw error }
            // A failed refresh withdraws the previous publication, including
            // in-flight reads of its children. A retry must start from discovery.
            stop()
            await refused()
            throw error
        }
    }

    private func validate(_ response: PinnedHTTPClient.Response, at url: URL,
                          document: Bool, maximum: Int) throws -> PinnedHTTPClient.Response {
        guard response.body.count <= maximum,
              let type = response.headers["content-type"]?.lowercased().split(separator: ";").first else {
            throw URLError(.badServerResponse)
        }
        let body: Data
        let mime: String
        if document {
            guard ["application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl", "audio/x-mpegurl"].contains(type),
                  let playlist = LiveMultiviewDirect.playlist(response.body, at: url) else { throw URLError(.cannotDecodeContentData) }
            if playlist.live {
                guard url != root || variants.isEmpty else { throw URLError(.cannotDecodeContentData) }
                segments[url] = playlist.children
            } else {
                guard url == root, segments[root] == nil, playlist.children.count <= 16 else {
                    throw URLError(.cannotDecodeContentData)
                }
                variants = playlist.children
                segments = segments.filter { variants.contains($0.key) }
            }
            body = playlist.body
            mime = "application/vnd.apple.mpegurl"
        } else {
            guard ["video/mp2t", "video/mpeg", "application/octet-stream"].contains(type),
                  LiveMultiviewDirect.clearTransportStream(response.body) else { throw URLError(.cannotDecodeContentData) }
            verified = true
            body = response.body
            mime = "video/mp2t"
        }
        return .init(statusCode: 200, headers: ["content-type": mime, "content-length": String(body.count),
                                                "cache-control": "no-store"], body: body)
    }

    private func admits(_ url: URL) -> Bool {
        !stopped && (url == root || variants.contains(url) || segments.values.contains { $0.contains(url) })
    }

    /// A tightened limit applies to existing panes even when the request is
    /// refused, returns a malformed document or never completes its body.
    static func admit(_ head: PinnedHTTPClient.ResponseHead, restrict: Restrict,
                      supplied: CoreMeta.LiveAllowance = .init()) async throws {
        let cap: Int?
        do { cap = try LiveMultiviewDirect.headerLimit(head.headers, supplied: supplied) } catch {
            _ = await restrict(0)
            throw error
        }
        if let cap {
            guard await restrict(cap), cap > 0 else { throw URLError(.badServerResponse) }
        }
        guard head.statusCode == 200, LiveResponsePermissions.multiview.allows(head.headers) else {
            throw URLError(.badServerResponse)
        }
    }

    /// Keep the pinned client's early owner check and byte/deadline caps. No
    /// header reaches the caller until the complete bounded body is admitted.
    static func fetch(_ request: PinnedHTTPClient.Request, maximum: Int,
                      current: @escaping Current, restrict: @escaping Restrict,
                      supplied: CoreMeta.LiveAllowance) async throws -> PinnedHTTPClient.Response {
        var limits = PinnedHTTPClient.Limits()
        limits.maximumStreamBytes = maximum
        limits.maximumStreamDuration = 15
        limits.timeout = 12
        limits.retryAfterSend = false
        let response = Buffer()
        try await PinnedHTTPClient.stream(request, limits: limits, current: current) { head in
            guard !Task.isCancelled, await current() else { throw CancellationError() }
            try await admit(head, restrict: restrict, supplied: supplied)
            await response.begin(head)
        } onBody: { bytes in
            try Task.checkCancellation()
            await response.append(bytes)
        }
        guard await current(), let result = await response.result else { throw CancellationError() }
        return result
    }

    private actor Buffer {
        private var head: PinnedHTTPClient.ResponseHead?
        private var bytes = Data()
        func begin(_ head: PinnedHTTPClient.ResponseHead) { self.head = head }
        func append(_ data: Data) { bytes.append(data) }
        var result: PinnedHTTPClient.Response? {
            head.map { .init(statusCode: $0.statusCode, headers: $0.headers, body: bytes) }
        }
    }
}
#endif

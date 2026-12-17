import Foundation
import Network

/// Loopback-only media gateway for streams produced by community JavaScript add-ons. Players receive an
/// opaque local URL rather than a provider URL, so every initial request, range retry, subtitle request, and
/// playlist child request crosses `PinnedHTTPClient` instead of letting a media framework resolve a hostname.
final class CommunityStreamGateway: @unchecked Sendable {
    typealias StreamOperation = @Sendable (
        PinnedHTTPClient.Request,
        @escaping @Sendable (PinnedHTTPClient.ResponseHead) async throws -> Void,
        @escaping @Sendable (Data) async throws -> Void
    ) async throws -> Void
    typealias NativeDebridURLPolicy = @Sendable (URL) -> Bool

    static let shared = CommunityStreamGateway()

    enum Failure: Error, Equatable {
        case unavailable
        case invalidStream
        case expired
        case malformedRequest
    }

    enum RouteScope: String, Sendable, Equatable {
        case community
        case debrid
        case jellyfin
        case buffered
    }

    struct Route: Sendable, Equatable {
        let upstream: URL
        let headers: [String: String]
        let scope: RouteScope
        var expiresAt: Date
        let hardExpiresAt: Date
        let providerID: String?
        var linkedFile: LinkedFile?
        var bufferedFile: BufferedFile?
        var communityGrant: UUID?
        var authorized: Bool { communityGrant.map(JSProviderPlaybackAuthority.shared.accepts) ?? true }
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "CommunityStreamGateway.listener")
    private var listener: NWListener?
    private var port: UInt16?
    private var routes: [String: Route] = [:]
    private var bufferedClients: [String: [ObjectIdentifier: NWConnection]] = [:]
    private let routeLifetime: TimeInterval = 60 * 30
    private let maximumRouteLifetime: TimeInterval = 60 * 60 * 6
    private let maximumRoutes = 256
    private let maximumPlaylistBytes = 2 * 1024 * 1024
    private let maximumClientHeaderBytes = 32 * 1024
    private let streamOperation: StreamOperation
    private let nativeDebridURLPolicy: NativeDebridURLPolicy

    private convenience init() {
        self.init(streamOperation: { request, onHead, onBody in
            try await PinnedHTTPClient.stream(request, onHead: onHead, onBody: onBody)
        }, nativeDebridURLPolicy: { url in DebridPublicURLPolicy.permits(url) })
    }

    init(streamOperation: @escaping StreamOperation,
         nativeDebridURLPolicy: @escaping NativeDebridURLPolicy = { url in DebridPublicURLPolicy.permits(url) }) {
        self.streamOperation = streamOperation
        self.nativeDebridURLPolicy = nativeDebridURLPolicy
    }

    /// Starts a listener bound to 127.0.0.1 only. It is intentionally never exposed on LAN interfaces.
    func start() async throws {
        try Task.checkCancellation()
        let pending = try lock.withLock { () throws -> NWListener in
            if let listener { return listener }
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let listener = try NWListener(using: parameters)
            self.listener = listener
            // Both handlers must be installed before start. A stale callback
            // from a stopped listener cannot publish a port for its replacement.
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener else { return }
                self.lock.withLock {
                    guard self.listener === listener else { return }
                    switch state {
                    case .ready: self.port = listener.port?.rawValue
                    case .failed, .cancelled, .waiting:
                        self.port = nil
                        self.listener = nil
                        listener.cancel()
                    default: break
                    }
                }
            }
            listener.start(queue: queue)
            return listener
        }
        for _ in 0..<100 {
            try Task.checkCancellation()
            let ready = try lock.withLock {
                guard listener === pending else { throw Failure.unavailable }
                return port != nil
            }
            if ready { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try lock.withLock {
            guard listener === pending else { throw Failure.unavailable }
            if port != nil { return }
            listener = nil
            pending.cancel()
            throw Failure.unavailable
        }
    }

    /// Launch paths call this early; route registration remains synchronous for existing player APIs.
    func startIfNeededAsync() {
        Task.detached(priority: .utility) { [weak self] in
            do { try await self?.start() }
            catch { DiagnosticsLog.log("community-gateway", "loopback listener unavailable") }
        }
    }

    func stop() {
        lock.lock()
        let listener = self.listener
        self.listener = nil
        self.port = nil
        self.routes.removeAll()
        cancelBufferedClientsLocked()
        lock.unlock()
        listener?.cancel()
    }

    /// Registers a provider URL and returns the only URL media clients may receive. No remote URL or request
    /// header is encoded into the local address. Every token is random, scoped to this process, and expires.
    func register(upstream: URL, headers: [String: String] = [:], providerID: String? = nil, now: Date = Date()) throws -> URL {
        try register(upstream: upstream, headers: headers, providerID: providerID, scope: .community, now: now)
    }

    /// Native debrid URLs are never handed to AVPlayer or libmpv. The listener is made ready before its opaque
    /// route is returned, and each request uses the pinned transport instead of letting a media framework resolve
    /// the destination itself.
    func registerNativeDebrid(upstream: URL) async throws -> URL {
        try await start()
        return try register(upstream: upstream, headers: [:], providerID: nil, scope: .debrid)
    }

    /// This route only accepts a prevalidated file. The URL, access token and
    /// upstream headers never cross the player boundary. An owner change invalidates
    /// both new seeks and an existing response before the next chunk is delivered.
    final class LinkedFile: Sendable, Equatable {
        let file: PinnedHTTPClient.JellyfinFile
        let current: @MainActor @Sendable () -> Bool
        let credential: @MainActor @Sendable () -> String?
        let report: @MainActor @Sendable (Int) -> Void

        init(file: PinnedHTTPClient.JellyfinFile, current: @escaping @MainActor @Sendable () -> Bool,
             credential: @escaping @MainActor @Sendable () -> String?, report: @escaping @MainActor @Sendable (Int) -> Void) {
            self.file = file
            self.current = current
            self.credential = credential
            self.report = report
        }

        static func == (lhs: LinkedFile, rhs: LinkedFile) -> Bool { lhs === rhs }

        func forward(method: String, range: String?, live: @escaping @Sendable () -> Bool,
                     onHead: @escaping @Sendable (PinnedHTTPClient.ResponseHead) async throws -> Void,
                     onBody: @escaping @Sendable (Data) async throws -> Void) async throws {
            let owns: @Sendable () async -> Bool = { [self] in
                guard live(), !Task.isCancelled else { return false }
                return await current()
            }
            guard await owns(), let authorization = await credential() else { throw Failure.expired }
            try await file.stream(method: method, range: range, authorization: authorization, current: owns) { [self] head in
                guard await owns() else { throw Failure.expired }
                if head.statusCode == 401 || head.statusCode == 403 { await report(head.statusCode) }
                guard head.statusCode == 200 || head.statusCode == 206 else { throw Failure.invalidStream }
                let type = (head.headers["content-type"] ?? "application/octet-stream").lowercased()
                guard !type.contains("mpegurl"), !type.contains("dash+xml") else { throw Failure.invalidStream }
                var headers = head.headers.filter { ["content-length", "content-range", "accept-ranges"].contains($0.key) }
                headers["content-type"] = type.range(of: #"^video/[a-z0-9.+-]+$"#, options: .regularExpression) == nil
                    ? "application/octet-stream" : type
                headers["cache-control"] = "no-store"
                try await onHead(.init(statusCode: head.statusCode, headers: headers))
            } onBody: { bytes in
                guard await owns() else { throw Failure.expired }
                if method != "HEAD" { try await onBody(bytes) }
            }
        }
    }

    func prepareLinkedFile() async throws {
        #if MEDIA_SERVER_FIXTURES
        lock.withLock { port = 18765 }
        #else
        try await start()
        #endif
    }

    func registerJellyfin(_ file: LinkedFile) async throws -> URL {
        try await prepareLinkedFile()
        guard await file.current(), !Task.isCancelled else { throw Failure.expired }
        return try register(upstream: file.file.url, headers: [:], providerID: nil, scope: .jellyfin, linkedFile: file)
    }

    /// A chooser inspection never renews a ticket. The transfer itself still
    /// checks the linked owner, credential and route on every request.
    func isCurrentJellyfinRoute(_ url: URL, now: Date = Date()) -> Bool {
        lock.withLock {
            let key = url.lastPathComponent
            guard let port, url.absoluteString == "http://127.0.0.1:\(port)/jellyfin/\(key)",
                  let route = routes[key], route.scope == .jellyfin, route.linkedFile != nil else { return false }
            return route.expiresAt > now && route.hardExpiresAt > now
        }
    }

    #if MEDIA_SERVER_FIXTURES
    func bufferedFileForFixture(_ url: URL) -> BufferedFile? { route(for: url.lastPathComponent)?.bufferedFile }
    func linkedFileForFixture(_ url: URL) -> LinkedFile? { route(for: url.lastPathComponent)?.linkedFile }
    #endif

    /// One player and one file. Only an accepted buffer can mint this route. A
    /// URL on its own (including a playlist child) cannot recreate the token.
    final class BufferedFile: Sendable, Equatable {
        typealias Reader = @Sendable (@escaping @Sendable () -> Bool) -> StreamOperation
        let stream: Reader

        init(stream: @escaping Reader) { self.stream = stream }

        static func == (lhs: BufferedFile, rhs: BufferedFile) -> Bool { lhs === rhs }
    }

    func registerBufferedFile(upstream: URL, file: BufferedFile) throws -> URL {
        try register(upstream: upstream, headers: [:], providerID: nil, scope: .buffered, bufferedFile: file)
    }

    func retireBufferedFile(_ url: URL) {
        lock.withLock {
            let key = url.lastPathComponent
            guard let port, url.absoluteString == "http://127.0.0.1:\(port)/buffered/\(key)",
                  routes[key]?.scope == .buffered else { return }
            routes[key] = nil
            cancelBufferedClientsLocked(key)
        }
    }

    private func cancelBufferedClientsLocked(_ key: String? = nil) {
        if let key {
            bufferedClients.removeValue(forKey: key)?.values.forEach { $0.cancel() }
        } else {
            for clients in bufferedClients.values { clients.values.forEach { $0.cancel() } }
            bufferedClients.removeAll()
        }
    }

    private func register(upstream: URL, headers: [String: String], providerID: String?, scope: RouteScope,
                          linkedFile: LinkedFile? = nil, bufferedFile: BufferedFile? = nil,
                          communityGrant: UUID? = nil, now: Date = Date()) throws -> URL {
        guard communityGrant.map(JSProviderPlaybackAuthority.shared.accepts) != false else { throw Failure.expired }
        switch scope {
        case .jellyfin: guard linkedFile?.file.url == upstream else { throw Failure.invalidStream }
        case .buffered: guard bufferedFile != nil else { throw Failure.invalidStream }
        default: guard isAllowed(upstream, scope: scope) else { throw Failure.invalidStream }
        }
        lock.lock()
        defer { lock.unlock() }
        pruneLocked(now: now)
        guard let port else { throw Failure.unavailable }
        if let token = routes.first(where: {
            $0.value.upstream == upstream && $0.value.headers == safeHeaders(headers)
                && $0.value.providerID == providerID && $0.value.scope == scope && $0.value.linkedFile == linkedFile
                && $0.value.bufferedFile == bufferedFile && $0.value.communityGrant == communityGrant
        })?.key {
            return URL(string: "http://127.0.0.1:\(port)/\(scope.rawValue)/\(token)")!
        }
        if routes.count >= maximumRoutes {
            // A player owns its buffered file until it is replaced or closed.
            // Listing hundreds of add-on sources must not break a later seek.
            guard let oldest = routes.lazy.filter({ $0.value.bufferedFile == nil })
                .min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key else { throw Failure.unavailable }
            routes[oldest] = nil
        }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        routes[token] = Route(upstream: upstream, headers: safeHeaders(headers), scope: scope, expiresAt: now.addingTimeInterval(routeLifetime),
                              hardExpiresAt: now.addingTimeInterval(maximumRouteLifetime), providerID: providerID, linkedFile: linkedFile,
                              bufferedFile: bufferedFile, communityGrant: communityGrant)
        return URL(string: "http://127.0.0.1:\(port)/\(scope.rawValue)/\(token)")!
    }

    /// Adapts only streams carrying the community-provider provenance marker. This is the integration seam for
    /// iOS, macOS, tvOS, download, subtitle, and warm callers without altering other provider behavior.
    func localURL(for stream: CoreStream, upstream: URL, now: Date = Date()) throws -> URL? {
        guard stream.isCommunityJavaScriptProvider, let grant = stream.communityPlaybackGrant else { return nil }
        return try register(upstream: upstream, headers: stream.requestHeaders ?? [:], providerID: stream.vortxProvider,
                            scope: .community, communityGrant: grant, now: now)
    }

    /// Compatibility bridge for the existing synchronous `CoreStream.playableURL` contract. Launch starts
    /// the listener ahead of source resolution; if the process has not reached ready state yet, returning nil
    /// is deliberately fail-closed (and a bounded async start is requested) rather than exposing the remote URL.
    func localURLIfReady(for stream: CoreStream, upstream: URL) -> URL? {
        do { return try localURL(for: stream, upstream: upstream) }
        catch Failure.unavailable { startIfNeededAsync(); return nil }
        catch { return nil }
    }

    func invalidateCommunity() {
        lock.withLock { routes = routes.filter { $0.value.scope != .community } }
    }

    func invalidate(providerID: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        if let providerID { routes = routes.filter { $0.value.providerID != providerID } }
        else { routes.removeAll(); cancelBufferedClientsLocked() }
    }

    private func accept(_ connection: NWConnection) {
        guard Self.isLoopbackPeer(connection.endpoint) else { connection.cancel(); return }
        let lifetime = GatewayClientLifetime()
        connection.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled: lifetime.cancel()
            default: break
            }
        }
        connection.start(queue: queue)
        receiveRequest(connection, buffer: Data(), lifetime: lifetime)
    }

    private static func isLoopbackPeer(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address): return address == IPv4Address("127.0.0.1")
        case .ipv6(let address): return address == IPv6Address("::1")
        case .name(let name, _): return name.lowercased() == "localhost"
        @unknown default: return false
        }
    }

    private func receiveRequest(_ connection: NWConnection, buffer: Data, lifetime: GatewayClientLifetime) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8 * 1024) { [weak self] content, _, complete, error in
            guard let self else { return }
            var buffer = buffer
            if let content { buffer.append(content) }
            if buffer.count > self.maximumClientHeaderBytes { self.reply(connection, status: "431 Request Header Fields Too Large"); return }
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if complete || error != nil { self.reply(connection, status: "400 Bad Request") } else { self.receiveRequest(connection, buffer: buffer, lifetime: lifetime) }
                return
            }
            guard let header = String(data: buffer[..<end.lowerBound], encoding: .utf8), let parsed = self.parseRequest(header) else {
                self.reply(connection, status: "400 Bad Request"); return
            }
            let task = Task { [weak self] in
                guard let self else { return }
                await self.serve(connection, request: parsed)
            }
            lifetime.install(task)
            if GatewayDownstreamReceivePolicy.shouldMonitor(initialRead: true, complete: complete, hasError: error != nil, lifetime: lifetime) {
                self.monitorDownstream(connection, lifetime: lifetime)
            }
        }
    }

    private func monitorDownstream(_ connection: NWConnection, lifetime: GatewayClientLifetime) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, complete, error in
            guard let self else { return }
            if GatewayDownstreamReceivePolicy.shouldMonitor(initialRead: false, complete: complete, hasError: error != nil, lifetime: lifetime) {
                self.monitorDownstream(connection, lifetime: lifetime)
            }
        }
    }

    private struct ClientRequest { let method: String; let token: String; let scope: RouteScope; let range: String? }

    private func parseRequest(_ header: String) -> ClientRequest? {
        let lines = header.components(separatedBy: "\r\n")
        guard let first = lines.first?.split(separator: " "), first.count == 3,
              first[0] == "GET" || first[0] == "HEAD", first[2] == "HTTP/1.1" else { return nil }
        let path = String(first[1])
        let pathParts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard pathParts.count == 2, let scope = RouteScope(rawValue: String(pathParts[0])),
              pathParts[1].count == 32, pathParts[1].allSatisfy({ $0.isHexDigit }) else { return nil }
        var range: String?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "range" {
                guard range == nil, validRange(value) else { return nil }
                range = value
            }
        }
        return ClientRequest(method: String(first[0]), token: String(pathParts[1]), scope: scope, range: range)
    }

    private func serve(_ connection: NWConnection, request: ClientRequest) async {
        guard let route = route(for: request.token), route.scope == request.scope, route.authorized else { reply(connection, status: "404 Not Found"); return }
        if request.scope == .jellyfin || request.scope == .buffered {
            let state = ForwardState(method: request.method, upstream: route.upstream, headers: [:], maximumPlaylistBytes: 0)
            do {
                let sendHead: @Sendable (PinnedHTTPClient.ResponseHead) async throws -> Void = { [self] head in
                    try await state.accept(head: head) { status, fields in
                        try await self.sendHead(connection, status: status, headers: fields)
                    }
                }
                let sendBody: @Sendable (Data) async throws -> Void = { [self] bytes in
                    try await self.sendBody(connection, body: bytes)
                }
                if let file = route.linkedFile {
                    try await file.forward(method: request.method, range: request.range, live: { [weak self] in
                        self?.route(for: request.token)?.linkedFile === file
                    }, onHead: sendHead, onBody: sendBody)
                } else if let file = route.bufferedFile {
                    let id = ObjectIdentifier(connection)
                    try lock.withLock {
                        guard routes[request.token]?.bufferedFile === file else { throw Failure.expired }
                        bufferedClients[request.token, default: [:]][id] = connection
                    }
                    defer {
                        lock.withLock {
                            bufferedClients[request.token]?[id] = nil
                            if bufferedClients[request.token]?.isEmpty == true { bufferedClients[request.token] = nil }
                        }
                    }
                    var fields = [String: String]()
                    if let range = request.range { fields["Range"] = range }
                    let live: @Sendable () -> Bool = { [self] in
                        refreshBufferedFile(request.token, file: file)
                    }
                    try await file.stream(live)(.init(url: route.upstream, method: request.method, headers: fields), { head in
                        guard live() else { throw Failure.expired }
                        try await sendHead(head)
                    }, { bytes in
                        guard live() else { throw Failure.expired }
                        try await sendBody(bytes)
                    })
                } else { throw Failure.invalidStream }
                connection.cancel()
            } catch {
                if state.hasSentHead { connection.cancel() }
                else { reply(connection, status: "403 Forbidden") }
            }
            return
        }
        var headers = route.headers
        if let range = request.range { headers["Range"] = range }
        do {
            try await forwardFollowingRedirects(connection, request: request, route: route, headers: headers)
        } catch PinnedHTTPClient.Failure.unsafeResolution {
            reply(connection, status: "403 Forbidden")
        } catch PinnedHTTPClient.Failure.timedOut {
            reply(connection, status: "504 Gateway Timeout")
        } catch PinnedHTTPClient.Failure.cancelled {
            connection.cancel()
        } catch GatewayForwardFailure.downstreamStarted {
            connection.cancel()
        } catch {
            reply(connection, status: "502 Bad Gateway")
        }
    }

    private struct RedirectReceived: Error { let head: PinnedHTTPClient.ResponseHead }
    private enum GatewayForwardFailure: Error { case downstreamStarted }

    /// Follows redirects and streams the first non-redirect response from the request that discovered it.
    /// The old probe-then-forward shape fetched the final origin twice, which doubled signed-CDN hits and could
    /// consume a one-use URL before the player received any bytes.
    private func forwardFollowingRedirects(_ connection: NWConnection, request: ClientRequest, route: Route,
                                            headers: [String: String]) async throws {
        var currentURL = route.upstream
        var currentHeaders = headers
        for hop in 0...3 {
            guard route.authorized else { throw Failure.expired }
            let state = ForwardState(method: request.method, upstream: currentURL, headers: currentHeaders,
                                     maximumPlaylistBytes: maximumPlaylistBytes)
            do {
                try await streamOperation(
                    .init(url: currentURL, method: request.method, headers: currentHeaders,
                          allowsInsecureHTTP: route.scope == .debrid),
                    { [weak self] head in
                        guard let self, route.authorized else { throw Failure.unavailable }
                        if (300...399).contains(head.statusCode) { throw RedirectReceived(head: head) }
                        try await state.accept(head: head, send: { status, responseHeaders in
                            try await self.sendHead(connection, status: status, headers: responseHeaders)
                        })
                    },
                    { [weak self] bytes in
                        guard let self, route.authorized else { throw Failure.unavailable }
                        try await state.accept(bytes: bytes, send: { body in
                            try await self.sendBody(connection, body: body)
                        })
                    }
                )
                guard route.authorized else { throw Failure.expired }
                if let body = try state.finish(rewrite: { body, base, routeHeaders, responseHeaders in
                    try self.rewritePlaylistIfNeeded(body, upstream: base, routeHeaders: routeHeaders,
                                                     responseHeaders: responseHeaders, route: route)
                }) {
                    let sent = request.method == "HEAD" ? Data() : body
                    try await sendHead(connection, status: state.status,
                                       headers: filteredHeaders(state.responseHeaders, bodyLength: body.count,
                                                                preserveLength: false))
                    if !sent.isEmpty { try await sendBody(connection, body: sent) }
                }
                connection.cancel()
                return
            } catch let redirect as RedirectReceived {
                guard hop < 3,
                      let value = redirect.head.headers["location"],
                      let next = URL(string: value, relativeTo: currentURL)?.absoluteURL,
                      isAllowed(next, scope: route.scope) else {
                    if route.scope == .debrid { throw PinnedHTTPClient.Failure.unsafeResolution }
                    throw PinnedHTTPClient.Failure.redirect(redirect.head.statusCode)
                }
                currentHeaders = CommunityGatewayTransportPolicy.childHeaders(currentHeaders, parent: currentURL, child: next)
                currentURL = next
            } catch {
                if state.hasSentHead { throw GatewayForwardFailure.downstreamStarted }
                throw error
            }
        }
        throw PinnedHTTPClient.Failure.redirect(310)
    }

    /// Renew during a long GET so a subsequent seek can still use this route.
    /// Avoid rebuilding or pruning the entire table on every network block.
    private func refreshBufferedFile(_ token: String, file: BufferedFile) -> Bool {
        lock.withLock {
            let now = Date()
            guard var route = routes[token], route.bufferedFile === file,
                  route.expiresAt > now, route.hardExpiresAt > now else { return false }
            if route.expiresAt < route.hardExpiresAt, route.expiresAt.timeIntervalSince(now) < routeLifetime / 2 {
                route.expiresAt = min(route.hardExpiresAt, now.addingTimeInterval(routeLifetime))
                routes[token] = route
            }
            return true
        }
    }

    private func route(for token: String, now: Date = Date()) -> Route? {
        lock.lock(); defer { lock.unlock() }
        pruneLocked(now: now)
        guard var route = routes[token], route.hardExpiresAt > now else { routes[token] = nil; return nil }
        // Renew only an active route, never beyond its immutable hard lifetime. This lets a long HLS session
        // survive normal token rotation while a forgotten token still disappears deterministically.
        route.expiresAt = min(route.hardExpiresAt, now.addingTimeInterval(routeLifetime))
        routes[token] = route
        return route
    }

    private func pruneLocked(now: Date) {
        routes = routes.filter { token, route in
            let live = route.hardExpiresAt > now && route.expiresAt > now
            if !live, route.bufferedFile != nil { cancelBufferedClientsLocked(token) }
            return live
        }
    }

    private func rewritePlaylistIfNeeded(_ body: Data, upstream: URL, routeHeaders: [String: String], responseHeaders: [String: String],
                                         route: Route) throws -> Data {
        let contentType = responseHeaders["content-type"]?.lowercased() ?? ""
        guard contentType.contains("mpegurl") || upstream.path.lowercased().hasSuffix(".m3u8"),
              let playlist = String(data: body, encoding: .utf8) else { return body }
        let rewritten = try playlist.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { line -> String in
            let text = String(line)
            if text.hasPrefix("#") { return try rewriteURIAttributes(in: text, upstream: upstream, headers: routeHeaders, route: route) }
            return try rewriteChild(text, upstream: upstream, headers: routeHeaders, route: route)
        }.joined(separator: "\n")
        return Data(rewritten.utf8)
    }

    private func rewriteURIAttributes(in line: String, upstream: URL, headers: [String: String], route: Route) throws -> String {
        // RFC 8216 URI attributes occur on KEY, MAP, MEDIA, I-FRAME-STREAM-INF, RENDITION-REPORT,
        // PRELOAD-HINT and SESSION-KEY variants. Match the attribute grammar rather than a small tag list.
        let expression = try? NSRegularExpression(pattern: "(?i)URI=(?:\\\"([^\\\"]*)\\\"|'([^']*)'|([^,\\s]*))")
        guard let expression else { return line }
        let range = NSRange(line.startIndex..., in: line)
        let matches = expression.matches(in: line, range: range).reversed()
        var output = line
        for match in matches {
            let captured = [1, 2, 3].compactMap { index -> Range<String.Index>? in
                let r = match.range(at: index); return r.location == NSNotFound ? nil : Range(r, in: output)
            }.first
            guard let captured else { continue }
            output.replaceSubrange(captured, with: try rewriteChild(String(output[captured]), upstream: upstream, headers: headers, route: route))
        }
        return output
    }

    private func rewriteChild(_ value: String, upstream: URL, headers: [String: String], route: Route) throws -> String {
        guard !value.isEmpty, let child = URL(string: value, relativeTo: upstream)?.absoluteURL else {
            if route.scope == .debrid || (!value.isEmpty && route.communityGrant != nil) {
                throw PinnedHTTPClient.Failure.unsafeResolution
            }
            return value
        }
        do {
            return try register(upstream: child, headers: CommunityGatewayTransportPolicy.childHeaders(headers, parent: upstream, child: child),
                                providerID: nil, scope: route.scope, communityGrant: route.communityGrant).absoluteString
        } catch {
            if route.scope == .debrid || route.communityGrant != nil { throw PinnedHTTPClient.Failure.unsafeResolution }
            return value
        }
    }

    private func isAllowed(_ url: URL, scope: RouteScope) -> Bool {
        switch scope {
        case .jellyfin, .buffered: return false // Never permit URL-only registration or playlist children.
        case .community:
            return url.scheme?.lowercased() == "https" && JSProviderURLPolicy.default.isAllowed(url)
        case .debrid:
            return nativeDebridURLPolicy(url)
        }
    }

    private func filteredHeaders(_ input: [String: String], bodyLength: Int, preserveLength: Bool) -> [String: String] {
        let allowed = Set(["content-type", "content-range", "content-length", "accept-ranges", "cache-control", "etag", "last-modified"])
        var result = input.reduce(into: [String: String]()) { partial, entry in
            if allowed.contains(entry.key.lowercased()), !entry.value.contains("\r"), !entry.value.contains("\n") { partial[entry.key.lowercased()] = entry.value }
        }
        if !preserveLength || result["content-length"] == nil { result["content-length"] = String(bodyLength) }
        result["connection"] = "close"
        return result
    }

    private func safeHeaders(_ input: [String: String]) -> [String: String] {
        StreamRequestHeaderPolicy.sanitized(input)
    }

    private func sendHead(_ connection: NWConnection, status: String, headers: [String: String]) async throws {
        var fields = ["HTTP/1.1 \(status)"]
        fields += headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
        try await send(connection, data: Data((fields.joined(separator: "\r\n") + "\r\n\r\n").utf8))
    }

    private func sendBody(_ connection: NWConnection, body: Data) async throws { try await send(connection, data: body) }

    private func send(_ connection: NWConnection, data: Data) async throws {
        try await withCheckedThrowingContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { error in
                if error == nil { continuation.resume() } else { continuation.resume(throwing: PinnedHTTPClient.Failure.connectionFailed) }
            })
        }
    }

    private func reply(_ connection: NWConnection, status: String, headers: [String: String] = [:], body: Data = Data()) {
        var fields = ["HTTP/1.1 \(status)"]
        fields += headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
        let head = Data((fields.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        connection.send(content: head + body, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func validRange(_ value: String) -> Bool {
        let bytes = value.utf8
        return value.hasPrefix("bytes=") && bytes.count <= 128 && bytes.allSatisfy { $0 == 45 || $0 == 44 || $0 == 61 || (48...57).contains($0) || $0 == 98 || $0 == 121 || $0 == 116 || $0 == 101 || $0 == 115 }
    }

    private func statusText(_ code: Int) -> String {
        switch code { case 200: return "OK"; case 206: return "Partial Content"; case 404: return "Not Found"; default: return "OK" }
    }
}

final class GatewayClientLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var cancelled = false

    func install(_ task: Task<Void, Never>) {
        lock.lock()
        if cancelled { lock.unlock(); task.cancel(); return }
        self.task = task
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        self.task = nil
        lock.unlock()
        task?.cancel()
    }
}

enum GatewayDownstreamReceivePolicy {
    /// Bytes plus EOF in the initial receive are a legal TCP half-close: the player finished its GET and may
    /// still read the response. Once the request was parsed without EOF, a later receive EOF or transport error
    /// is a disconnect and cancels upstream. NWConnection failed/cancelled state is the remaining close signal.
    static func shouldMonitor(initialRead: Bool, complete: Bool, hasError: Bool, lifetime: GatewayClientLifetime) -> Bool {
        if hasError || (complete && !initialRead) { lifetime.cancel(); return false }
        return !complete
    }
}

enum CommunityGatewayTransportPolicy {
    static func childHeaders(_ headers: [String: String], parent: URL, child: URL) -> [String: String] {
        guard !sameOrigin(parent, child) else { return headers }
        let sensitive = Set(["authorization", "cookie", "origin", "referer"])
        return headers.filter { !sensitive.contains($0.key.lowercased()) }
    }

    static func sameOrigin(_ first: URL, _ second: URL) -> Bool {
        first.scheme?.lowercased() == second.scheme?.lowercased()
            && first.host?.lowercased() == second.host?.lowercased()
            && effectivePort(first) == effectivePort(second)
    }

    private static func effectivePort(_ url: URL) -> Int? {
        url.port ?? (url.scheme?.lowercased() == "https" ? 443 : url.scheme?.lowercased() == "http" ? 80 : nil)
    }
}

/// Mutable per-client forwarding state. Access is serialized by `PinnedHTTPClient.stream`: a new upstream
/// receive is scheduled only after the previous callback returns, so this object cannot observe concurrent
/// body mutation and does not need an actor or an unbounded queue.
private final class ForwardState: @unchecked Sendable {
    let method: String
    let upstream: URL
    let routeHeaders: [String: String]
    let maximumPlaylistBytes: Int
    private(set) var responseHeaders: [String: String] = [:]
    private(set) var status = "502 Bad Gateway"
    private var playlist = false
    private var playlistBody = Data()
    private var headSent = false

    var hasSentHead: Bool { headSent }

    init(method: String, upstream: URL, headers: [String: String], maximumPlaylistBytes: Int) {
        self.method = method; self.upstream = upstream; self.routeHeaders = headers; self.maximumPlaylistBytes = maximumPlaylistBytes
    }

    func accept(head: PinnedHTTPClient.ResponseHead, send: @escaping @Sendable (String, [String: String]) async throws -> Void) async throws {
        responseHeaders = head.headers
        status = "\(head.statusCode) \(Self.statusText(head.statusCode))"
        let type = head.headers["content-type"]?.lowercased() ?? ""
        playlist = type.contains("mpegurl") || upstream.path.lowercased().hasSuffix(".m3u8")
        if !playlist {
            let length = Int(head.headers["content-length"] ?? "") ?? 0
            try await send(status, Self.filtered(head.headers, length: method == "HEAD" ? length : length, preserveLength: true))
            headSent = true
        }
    }

    func accept(bytes: Data, send: @escaping @Sendable (Data) async throws -> Void) async throws {
        if playlist {
            guard playlistBody.count <= maximumPlaylistBytes - bytes.count else { throw PinnedHTTPClient.Failure.responseTooLarge }
            playlistBody.append(bytes)
        } else if method != "HEAD" {
            try await send(bytes)
        }
    }

    func finish(rewrite: (Data, URL, [String: String], [String: String]) throws -> Data) throws -> Data? {
        guard playlist else { return nil }
        return try rewrite(playlistBody, upstream, routeHeaders, responseHeaders)
    }

    private static func filtered(_ headers: [String: String], length: Int, preserveLength: Bool) -> [String: String] {
        let allowed = Set(["content-type", "content-range", "content-length", "accept-ranges", "cache-control", "etag", "last-modified"])
        var out = headers.filter { allowed.contains($0.key.lowercased()) && !$0.value.contains("\r") && !$0.value.contains("\n") }
        if !preserveLength { out["content-length"] = String(length) }
        out["connection"] = "close"
        return out
    }

    private static func statusText(_ code: Int) -> String {
        switch code { case 200: return "OK"; case 206: return "Partial Content"; case 204: return "No Content"; case 404: return "Not Found"; case 416: return "Range Not Satisfiable"; default: return "OK" }
    }
}

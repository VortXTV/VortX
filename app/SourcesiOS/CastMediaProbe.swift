#if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
import Foundation
import Darwin

/// Sender preflight rejects unsafe endpoints and redirects; it cannot prove another device's routing,
/// codec support, or DNS. Only the receiver's matching media status transfers playback ownership.
final class CastMediaProbe: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Failure: LocalizedError {
        case unavailable, unsafe, format
        var errorDescription: String? {
            switch self {
            case .unavailable: return "The Cast source could not be reached. Check your Wi-Fi and source."
            case .unsafe: return "This source is local-only or redirects to an endpoint that cannot be shared with a receiver."
            case .format: return "The standard Cast receiver needs MP4, WebM, DASH or HLS. Choose another source; VortX does not convert this file for Cast."
            }
        }
    }
    // One explicit action owns the DNS check and one header task at a time.
    // Never let a cancelled HEAD callback finish a later ranged request.
    private let headerLock = NSLock()
    private var resolution: CheckedContinuation<Bool, Error>?
    private var headerContinuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var headerTask: URLSessionDataTask?
    private var started = false
    private var stopped: Error?
    typealias ConfigurationFactory = @Sendable () -> URLSessionConfiguration
    private let makeConfiguration: ConfigurationFactory
    private let selectedServer: URL?
    private let torrent: Bool
    private let localTorrentBase: URL?
    private let observedVideo: Bool
    init(selectedServer: URL?, torrent: Bool, localTorrentBase: URL? = nil,
         observedVideo: Bool = false, makeConfiguration: @escaping ConfigurationFactory = { .ephemeral }) {
        self.selectedServer = selectedServer; self.torrent = torrent; self.localTorrentBase = localTorrentBase
        self.observedVideo = observedVideo
        self.makeConfiguration = makeConfiguration
    }

    func prepare(_ url: URL, isCurrent: @MainActor @Sendable () -> Bool = { true }) async throws -> (URL, String, Bool) {
        let first = headerLock.withLock {
            defer { started = true }
            return !started
        }
        guard first else { throw Failure.unavailable }
        // A single deadline includes address resolution, redirects and the optional range check.
        let timeout = DispatchWorkItem { [weak self] in self?.stop(Failure.unavailable) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 12, execute: timeout)
        defer { timeout.cancel() }
        return try await withTaskCancellationHandler {
            try await resolve(url, isCurrent: isCurrent)
        } onCancel: { self.stop(CancellationError()) }
    }

    private func resolve(_ url: URL, isCurrent: @MainActor @Sendable () -> Bool) async throws -> (URL, String, Bool) {
        let config = makeConfiguration()
        config.httpCookieStorage = nil; config.httpShouldSetCookies = false; config.urlCredentialStorage = nil
        config.httpAdditionalHeaders = nil; config.urlCache = nil
        config.timeoutIntervalForRequest = 6; config.timeoutIntervalForResource = 12
        let callbacks = OperationQueue()
        callbacks.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: config, delegate: self, delegateQueue: callbacks)
        defer { session.invalidateAndCancel() }
        var destination = url
        var visited: Set<URL> = [url]
        var ranged = false
        var needsEvidence = false
        var canRetry = !torrent && localTorrentBase == nil
        while true {
            try Task.checkCancellation()
            canRetry = canRetry && destination.query == nil
            needsEvidence = needsEvidence || GoogleCastFormatPolicy.contentType(responseType: nil, url: destination) == nil
            if !torrent && (ranged || needsEvidence) && !canRetry { throw Failure.format }
            guard try await permitted(destination) else { throw Failure.unsafe }
            guard await isCurrent() else { throw CancellationError() }
            var request = URLRequest(url: destination)
            request.httpMethod = ranged ? "GET" : "HEAD"
            if ranged {
                request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            }
            request.httpShouldHandleCookies = false
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let response = try await headers(in: session, request: request)
            try Task.checkCancellation()
            guard await isCurrent() else { throw CancellationError() }
            if let stopped = headerLock.withLock({ stopped }) { throw stopped }
            guard response.url == destination else { throw Failure.unsafe }
            let status = response.statusCode
            if [301, 302, 303, 307, 308].contains(status) {
                guard localTorrentBase == nil, visited.count < 4,
                      let location = response.value(forHTTPHeaderField: "Location"),
                      let next = URL(string: location, relativeTo: destination)?.absoluteURL,
                      destination.scheme?.lowercased() != "https" || next.scheme?.lowercased() == "https",
                      visited.insert(next).inserted else { throw Failure.unsafe }
                destination = next
                continue
            }
            let mime = response.value(forHTTPHeaderField: "Content-Type")?
                .components(separatedBy: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
            let type = GoogleCastFormatPolicy.contentType(responseType: mime, url: destination,
                                                         observedVideo: observedVideo && !torrent)
            if !ranged && canRetry && (status == 405 || status == 501 ||
                ((status == 200 || status == 206) && type == nil &&
                    (mime == nil || mime == "" || mime == "application/octet-stream"))) {
                ranged = true
                continue
            }
            guard status == 200 || status == 206 else { throw Failure.unavailable }
            guard let type else { throw Failure.format }
            if localTorrentBase != nil && type != "video/mp4" { throw Failure.format }
            let allowsCaptions = !torrent && destination == url && destination.scheme == "https"
                && ["video/mp4", "video/webm"].contains(type)
                && response.value(forHTTPHeaderField: "Access-Control-Allow-Origin") == "*"
                && response.value(forHTTPHeaderField: "Access-Control-Allow-Credentials") == nil
            return (destination, type, allowsCaptions)
        }
    }

    private func permitted(_ url: URL) async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            headerLock.lock()
            if let stopped {
                headerLock.unlock()
                continuation.resume(throwing: stopped)
                return
            }
            resolution = continuation
            headerLock.unlock()
            DispatchQueue.global(qos: .utility).async {
                let allowed = self.allowed(url)
                let pending = self.headerLock.withLock {
                    defer { self.resolution = nil }
                    return self.resolution
                }
                pending?.resume(returning: allowed)
            }
        }
    }

    private func headers(in session: URLSession, request: URLRequest) async throws -> HTTPURLResponse {
        try await withCheckedThrowingContinuation { continuation in
            let task = session.dataTask(with: request)
            headerLock.lock()
            if let stopped {
                headerLock.unlock()
                task.cancel()
                continuation.resume(throwing: stopped)
                return
            }
            headerContinuation = continuation; headerTask = task
            headerLock.unlock()
            task.resume()
        }
    }

    private func stop(_ error: Error) {
        headerLock.lock()
        stopped = error
        let address = resolution; resolution = nil
        let continuation = headerContinuation; headerContinuation = nil
        let task = headerTask; headerTask = nil
        headerLock.unlock()
        task?.cancel()
        address?.resume(throwing: error)
        continuation?.resume(throwing: error)
    }

    private func finishHeaders(_ source: URLSessionTask, _ result: Result<HTTPURLResponse, Error>,
                               cancelResponse: (@Sendable (URLSession.ResponseDisposition) -> Void)? = nil) {
        headerLock.lock()
        guard source === headerTask else {
            headerLock.unlock()
            cancelResponse?(.cancel)
            return
        }
        let continuation = headerContinuation; headerContinuation = nil
        let task = headerTask; headerTask = nil
        headerLock.unlock()
        // Claim the continuation before cancellation can synchronously or asynchronously complete the
        // task. Deny body delivery before waking prepare(), independently of delegate callback ordering.
        cancelResponse?(.cancel)
        task?.cancel()
        continuation?.resume(with: result)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        // Deny body delivery before returning response metadata. The async data(for:) convenience API
        // would otherwise be allowed to retain a misbehaving server's entire HEAD response body.
        if let response = response as? HTTPURLResponse {
            finishHeaders(dataTask, .success(response), cancelResponse: completionHandler)
        } else {
            finishHeaders(dataTask, .failure(Failure.unavailable), cancelResponse: completionHandler)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        // Defensive only: body delivery was denied above. Never append, iterate or retain the bytes.
        dataTask.cancel()
        finishHeaders(dataTask, .failure(Failure.unavailable))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // The expected cancellation after a successful header receipt finds no continuation left.
        finishHeaders(task, .failure(error ?? Failure.unavailable))
    }

    private func allowed(_ url: URL) -> Bool {
        if let base = localTorrentBase { return CastTorrentRelayPolicy.sourceIsPinned(url, nativeBase: base) }
        guard torrent ? ReceiverURLPolicy.permitsTorrent(url, selectedServer: selectedServer)
                : ReceiverURLPolicy.permits(url, selectedServer: selectedServer), let host = url.host else { return false }
        let unbracketed = ReceiverURLPolicy.normalizedHost(host)
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(unbracketed, nil, nil, &list) == 0, let first = list else { return false }
        defer { freeaddrinfo(first) }
        var node: UnsafeMutablePointer<addrinfo>? = first
        var found = false
        while let current = node {
            defer { node = current.pointee.ai_next }
            guard current.pointee.ai_family == AF_INET || current.pointee.ai_family == AF_INET6 else { continue }
            var numeric = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(current.pointee.ai_addr, current.pointee.ai_addrlen,
                              &numeric, socklen_t(numeric.count), nil, 0, NI_NUMERICHOST) == 0 else { return false }
            let scope = ReceiverURLPolicy.scope(String(decoding: numeric.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
            if scope == .forbidden { return false }
            if scope == .lan, !(selectedServer.map { ReceiverURLPolicy.sameOrigin(url, $0) } ?? false) { return false }
            found = true
        }
        return found
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // Rebuild each hop above with the original method, range and admission checks.
        completionHandler(nil)
    }
}
#endif

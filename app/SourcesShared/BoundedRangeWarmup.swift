import Foundation

/// Reads at most a bounded prefix (or one bounded later range) and accepts only an HTTP range response.
/// A server that ignores Range is canceled before its media body is retained.
enum BoundedRangeWarmup {
    struct Origin: Equatable, Sendable {
        let scheme: String
        let host: String
        let port: Int
    }

    struct Result: Equatable, Sendable {
        let statusCode: Int
        let byteCount: Int
        /// The resource's full size from `Content-Range`; nil when the server sent `*` or no usable size.
        let totalLength: Int?

        init(statusCode: Int, byteCount: Int, totalLength: Int? = nil) {
            self.statusCode = statusCode
            self.byteCount = byteCount
            self.totalLength = totalLength
        }
    }

    /// What one warm did on the network: the status of the last answer, the redirect hops followed, the URL
    /// and host that answered, its media type and full size, time to that answer, total time and the bytes
    /// kept. `logFields` (also what printing a receipt shows) names hosts only: a media URL can carry a token
    /// in its path or query, so `finalURL` is kept for the caller and never written to a log.
    struct Receipt: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        /// One followed redirect, by host.
        struct Hop: Equatable, Sendable {
            let statusCode: Int
            let fromHost: String
            let toHost: String
        }

        enum Outcome: String, Sendable {
            case ok
            case refused
            case transport
            case canceled
            case empty
            case invalid
        }

        let outcome: Outcome
        let statusCode: Int?
        let redirectHops: Int
        let finalHost: String?
        let ttfbMs: Int?
        let totalMs: Int
        let byteCount: Int
        let hops: [Hop]
        /// The URL that answered last. Never logged.
        let finalURL: URL?
        /// The last answer's `Content-Type` as sent.
        let contentType: String?
        /// The full size the last answer stated: a 206's `Content-Range` total or a 200's `Content-Length`.
        let totalLength: Int?

        init(outcome: Outcome, statusCode: Int?, redirectHops: Int, finalHost: String?, ttfbMs: Int?,
             totalMs: Int, byteCount: Int, hops: [Hop] = [], finalURL: URL? = nil, contentType: String? = nil,
             totalLength: Int? = nil) {
            self.outcome = outcome
            self.statusCode = statusCode
            self.redirectHops = redirectHops
            self.finalHost = finalHost
            self.ttfbMs = ttfbMs
            self.totalMs = totalMs
            self.byteCount = byteCount
            self.hops = hops
            self.finalURL = finalURL
            self.contentType = contentType
            self.totalLength = totalLength
        }

        var logFields: String {
            "status=\(statusCode.map(String.init) ?? "-") hops=\(redirectHops) host=\(finalHost ?? "-") "
                + "ttfbMs=\(ttfbMs.map(String.init) ?? "-") totalMs=\(totalMs) bytes=\(byteCount) "
                + "total=\(totalLength.map(String.init) ?? "-") type=\(Self.mediaType(contentType) ?? "-") "
                + "outcome=\(outcome.rawValue)"
        }

        var description: String { logFields }
        var debugDescription: String { logFields }

        /// The bare media type of a `Content-Type` value (`video/x-matroska`), lowercased and limited to token
        /// characters, so a server's header cannot carry other text into a log or a decision.
        static func mediaType(_ raw: String?) -> String? {
            guard let raw, let bare = raw.split(separator: ";", maxSplits: 1,
                                                omittingEmptySubsequences: false).first else { return nil }
            let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789/.+-")
            let type = String(bare.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                .filter { allowed.contains($0) }.prefix(64))
            return type.isEmpty ? nil : type
        }
    }

    /// One warm's bounded result together with its receipt, refused or not.
    struct Probe: Sendable {
        let result: Swift.Result<Result, WarmupError>
        let receipt: Receipt
    }

    enum WarmupError: Error, Equatable {
        case invalidResponse
        case rangeNotHonored(statusCode: Int)
        case emptyResponse
        case canceled
        case transport
    }

    static let defaultLimit = 16 * 1_024 * 1_024

    static func origin(of url: URL) -> Origin? {
        guard let rawScheme = url.scheme?.lowercased(),
              let rawHost = url.host?.lowercased(),
              !rawHost.isEmpty else { return nil }
        let defaultPort: Int
        switch rawScheme {
        case "http":
            defaultPort = 80
        case "https":
            defaultPort = 443
        default:
            return nil
        }
        return Origin(
            scheme: rawScheme,
            host: rawHost,
            port: url.port ?? defaultPort
        )
    }

    static func isSameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let lhsOrigin = origin(of: lhs),
              let rhsOrigin = origin(of: rhs) else { return false }
        return lhsOrigin == rhsOrigin
    }

    /// Preserve required add-on headers only inside the exact scheme, host and effective-port origin.
    /// A cross-origin hop gets a new GET containing only the bounded Range request and the request's
    /// User-Agent, which FFmpeg also sends on every hop: a resolver behind the redirect then sees the same
    /// client the player is. No caller-supplied cookie, authorization or custom header can cross that boundary.
    static func redirectRequest(
        from source: URLRequest,
        to proposed: URLRequest
    ) -> URLRequest? {
        guard let sourceURL = source.url,
              let targetURL = proposed.url,
              origin(of: targetURL) != nil,
              targetURL.user == nil,
              targetURL.password == nil,
              let range = source.value(forHTTPHeaderField: "Range"),
              isValidRangeHeader(range) else { return nil }

        if isSameOrigin(sourceURL, targetURL) {
            var retained = proposed
            retained.httpMethod = "GET"
            retained.httpBody = nil
            retained.httpShouldHandleCookies = false
            for (name, value) in source.allHTTPHeaderFields ?? [:] {
                retained.setValue(value, forHTTPHeaderField: name)
            }
            return retained
        }

        var sanitized = URLRequest(
            url: targetURL,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: source.timeoutInterval
        )
        sanitized.httpMethod = "GET"
        sanitized.httpShouldHandleCookies = false
        sanitized.setValue(range, forHTTPHeaderField: "Range")
        if let userAgent = source.value(forHTTPHeaderField: "User-Agent") {
            sanitized.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        return sanitized
    }

    /// Only a closed `bytes=start-end` range may cross a redirect: the bounded prefix or one bounded later
    /// range. Open, suffix and inverted ranges are refused.
    private static func isValidRangeHeader(_ value: String) -> Bool {
        let normalized = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard normalized.hasPrefix("bytes=") else { return false }
        let bounds = normalized.dropFirst("bytes=".count)
            .split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2,
              bounds.allSatisfy({ (bound: Substring) -> Bool in
                  !bound.isEmpty && bound.allSatisfy(\.isASCII) && bound.allSatisfy(\.isNumber)
              }),
              let start = Int(bounds[0]),
              let end = Int(bounds[1]) else { return false }
        return start <= end
    }

    /// Accepts only a 206 whose `Content-Range` starts at exactly `requestedStart` and stays inside the
    /// `requestedLimit` bytes asked for. A shorter answer inside that bound is accepted.
    static func acceptsRangeResponse(
        statusCode: Int,
        contentRange: String?,
        requestedLimit: Int = defaultLimit,
        requestedStart: Int = 0
    ) -> Bool {
        guard statusCode == 206, let contentRange else { return false }
        let normalized = contentRange
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard normalized.hasPrefix("bytes "),
              requestedLimit > 0,
              requestedStart >= 0 else { return false }
        let value = normalized.dropFirst("bytes ".count)
        let slashParts = value.split(separator: "/", maxSplits: 1)
        guard slashParts.count == 2 else { return false }
        let bounds = slashParts[0].split(separator: "-", maxSplits: 1)
        guard bounds.count == 2,
              let start = Int(bounds[0]),
              let end = Int(bounds[1]),
              start == requestedStart,
              end >= start,
              end - start < requestedLimit else { return false }
        return true
    }

    /// The resource's full size from a `Content-Range` header (`bytes 0-8388607/734003200`). nil for an unknown
    /// size (`*`), a malformed header or no header.
    static func totalLength(contentRange: String?) -> Int? {
        guard let contentRange else { return nil }
        let normalized = contentRange
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard normalized.hasPrefix("bytes ") else { return nil }
        let slashParts = normalized.dropFirst("bytes ".count).split(separator: "/", maxSplits: 1)
        guard slashParts.count == 2, let total = Int(slashParts[1]), total > 0 else { return nil }
        return total
    }

    static func acceptedBytes(current: Int, incoming: Int, limit: Int) -> Int {
        guard current >= 0, incoming > 0, limit > current else { return 0 }
        return min(incoming, limit - current)
    }

    static func fetch(
        _ request: URLRequest,
        limit: Int = defaultLimit,
        configuration: URLSessionConfiguration = .ephemeral,
        report: (@Sendable (Receipt) -> Void)? = nil
    ) async throws -> Result {
        guard limit > 0 else { throw WarmupError.emptyResponse }
        let loader = BoundedRangeLoader(start: 0, limit: limit, configuration: configuration, report: report)
        return try await loader.run(request)
    }

    /// `fetch` that also hands back the receipt, so a caller can read the redirect capture of a refused warm
    /// too. Never throws: the outcome is in `result`.
    static func probe(
        _ request: URLRequest,
        limit: Int = defaultLimit,
        configuration: URLSessionConfiguration = .ephemeral
    ) async -> Probe {
        guard limit > 0 else {
            return Probe(result: .failure(.emptyResponse), receipt: Receipt(
                outcome: .empty, statusCode: nil, redirectHops: 0, finalHost: nil, ttfbMs: nil, totalMs: 0,
                byteCount: 0))
        }
        let loader = BoundedRangeLoader(start: 0, limit: limit, configuration: configuration, report: nil)
        let result: Swift.Result<Result, WarmupError>
        do {
            result = .success(try await loader.run(request))
        } catch {
            result = .failure(error as? WarmupError ?? .transport)
        }
        let receipt = loader.finishedReceipt ?? Receipt(
            outcome: .transport, statusCode: nil, redirectHops: 0, finalHost: nil, ttfbMs: nil, totalMs: 0,
            byteCount: 0)
        return Probe(result: result, receipt: receipt)
    }

    /// One bounded read of a later byte range of the same resource (a file's tail). The request's Range is
    /// replaced by exactly `range`, and only a 206 starting at that offset is accepted.
    static func fetch(
        _ request: URLRequest,
        range: ClosedRange<Int>,
        configuration: URLSessionConfiguration = .ephemeral,
        report: (@Sendable (Receipt) -> Void)? = nil
    ) async throws -> Result {
        guard range.lowerBound >= 0 else { throw WarmupError.emptyResponse }
        var ranged = request
        ranged.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        let loader = BoundedRangeLoader(start: range.lowerBound, limit: range.count, configuration: configuration,
                                        report: report)
        return try await loader.run(ranged)
    }
}

private final class BoundedRangeLoader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let start: Int
    private let limit: Int
    private let configuration: URLSessionConfiguration
    private let report: (@Sendable (BoundedRangeWarmup.Receipt) -> Void)?
    private let lock = NSLock()
    private var continuation: CheckedContinuation<BoundedRangeWarmup.Result, Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var statusCode = 0
    private var totalLength: Int?
    private var receivedBytes = 0
    private var rangeAccepted = false
    private var finished = false
    private var cancelRequested = false
    private var startedNs: UInt64?
    private var firstResponseNs: UInt64?
    private var observedStatus: Int?
    private var answeringHost: String?
    private var redirectHops = 0
    private var hops: [BoundedRangeWarmup.Receipt.Hop] = []
    private var answeringURL: URL?
    private var contentType: String?
    private var statedTotal: Int?
    private var receipt: BoundedRangeWarmup.Receipt?

    /// The receipt of the finished warm; nil until it finishes.
    var finishedReceipt: BoundedRangeWarmup.Receipt? {
        lock.lock(); defer { lock.unlock() }
        return receipt
    }

    init(start: Int, limit: Int, configuration: URLSessionConfiguration,
         report: (@Sendable (BoundedRangeWarmup.Receipt) -> Void)?) {
        self.start = start
        self.limit = limit
        self.configuration = configuration
        self.report = report
    }

    func run(_ request: URLRequest) async throws -> BoundedRangeWarmup.Result {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                configuration.urlCache = nil
                configuration.httpCookieStorage = nil
                configuration.httpShouldSetCookies = false
                configuration.httpCookieAcceptPolicy = .never
                configuration.urlCredentialStorage = nil
                let session = URLSession(
                    configuration: configuration,
                    delegate: self,
                    delegateQueue: nil
                )
                var request = request
                request.httpShouldHandleCookies = false
                let task = session.dataTask(with: request)

                lock.lock()
                self.continuation = continuation
                self.session = session
                self.task = task
                startedNs = DispatchTime.now().uptimeNanoseconds
                let wasCanceled = cancelRequested
                lock.unlock()

                if wasCanceled {
                    finish(.failure(BoundedRangeWarmup.WarmupError.canceled))
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var source = task.currentRequest ?? task.originalRequest
        if source?.url != response.url { source?.url = response.url }
        guard let source else {
            completionHandler(nil)
            finish(.failure(BoundedRangeWarmup.WarmupError.transport))
            return
        }
        let redirect = BoundedRangeWarmup.redirectRequest(from: source, to: request)
        if redirect != nil {
            lock.lock()
            redirectHops += 1
            hops.append(.init(statusCode: response.statusCode,
                              fromHost: response.url?.host?.lowercased() ?? "-",
                              toHost: request.url?.host?.lowercased() ?? "-"))
            lock.unlock()
        }
        completionHandler(redirect)
        if redirect == nil {
            finish(.failure(BoundedRangeWarmup.WarmupError.transport))
        }
    }

    private func cancel() {
        lock.lock()
        cancelRequested = true
        let hasContinuation = continuation != nil
        lock.unlock()
        if hasContinuation {
            finish(.failure(BoundedRangeWarmup.WarmupError.canceled))
        }
    }

    private func finish(
        _ result: Result<BoundedRangeWarmup.Result, Error>
    ) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        let session = self.session
        self.continuation = nil
        self.task = nil
        self.session = nil
        let receipt = receiptLocked(for: result)
        self.receipt = receipt
        lock.unlock()

        session?.invalidateAndCancel()
        report?(receipt)
        continuation?.resume(with: result)
    }

    /// Caller holds `lock`.
    private func receiptLocked(
        for result: Result<BoundedRangeWarmup.Result, Error>
    ) -> BoundedRangeWarmup.Receipt {
        let now = DispatchTime.now().uptimeNanoseconds
        let began = startedNs ?? now
        let outcome: BoundedRangeWarmup.Receipt.Outcome
        let bytes: Int
        switch result {
        case .success(let value):
            outcome = .ok
            bytes = value.byteCount
        case .failure(let error):
            bytes = 0
            switch error as? BoundedRangeWarmup.WarmupError {
            case .rangeNotHonored?: outcome = .refused
            case .canceled?: outcome = .canceled
            case .emptyResponse?: outcome = .empty
            case .invalidResponse?: outcome = .invalid
            case .transport?, nil: outcome = .transport
            }
        }
        return BoundedRangeWarmup.Receipt(
            outcome: outcome,
            statusCode: observedStatus,
            redirectHops: redirectHops,
            finalHost: answeringHost,
            ttfbMs: firstResponseNs.map { Int(($0 > began ? $0 - began : 0) / 1_000_000) },
            totalMs: Int((now > began ? now - began : 0) / 1_000_000),
            byteCount: bytes,
            hops: hops,
            finalURL: answeringURL,
            contentType: contentType,
            totalLength: statedTotal
        )
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        if firstResponseNs == nil { firstResponseNs = DispatchTime.now().uptimeNanoseconds }
        observedStatus = (response as? HTTPURLResponse)?.statusCode
        answeringHost = response.url?.host?.lowercased()
        answeringURL = response.url
        if let http = response as? HTTPURLResponse {
            contentType = http.value(forHTTPHeaderField: "Content-Type")
            switch http.statusCode {
            case 206:
                statedTotal = BoundedRangeWarmup.totalLength(
                    contentRange: http.value(forHTTPHeaderField: "Content-Range"))
            case 200:
                statedTotal = http.expectedContentLength > 0 ? Int(http.expectedContentLength) : nil
            default:
                statedTotal = nil
            }
        }
        lock.unlock()
        guard let response = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(.failure(BoundedRangeWarmup.WarmupError.invalidResponse))
            return
        }
        let contentRange = response.value(forHTTPHeaderField: "Content-Range")
        guard BoundedRangeWarmup.acceptsRangeResponse(
            statusCode: response.statusCode,
            contentRange: contentRange,
            requestedLimit: limit,
            requestedStart: start
        ) else {
            completionHandler(.cancel)
            finish(.failure(
                BoundedRangeWarmup.WarmupError.rangeNotHonored(
                    statusCode: response.statusCode
                )
            ))
            return
        }

        lock.lock()
        statusCode = response.statusCode
        totalLength = BoundedRangeWarmup.totalLength(contentRange: contentRange)
        rangeAccepted = true
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        lock.lock()
        let accepted = BoundedRangeWarmup.acceptedBytes(
            current: receivedBytes,
            incoming: data.count,
            limit: limit
        )
        receivedBytes += accepted
        let reachedLimit = receivedBytes >= limit
        let result = BoundedRangeWarmup.Result(
            statusCode: statusCode,
            byteCount: receivedBytes,
            totalLength: totalLength
        )
        lock.unlock()

        if reachedLimit {
            finish(.success(result))
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        lock.lock()
        let accepted = rangeAccepted
        let count = receivedBytes
        let status = statusCode
        let total = totalLength
        let wasCanceled = cancelRequested
        lock.unlock()

        if wasCanceled {
            finish(.failure(BoundedRangeWarmup.WarmupError.canceled))
        } else if error != nil {
            finish(.failure(BoundedRangeWarmup.WarmupError.transport))
        } else if accepted, count > 0 {
            finish(.success(.init(statusCode: status, byteCount: count, totalLength: total)))
        } else {
            finish(.failure(BoundedRangeWarmup.WarmupError.emptyResponse))
        }
    }
}

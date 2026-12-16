import Foundation

/// Sends tracker-bearing torrent create requests without ever replaying their POST body to a redirect target.
///
/// A create body contains the torrent hash and tracker list. URLSession's default 307/308 handling preserves
/// the method and body, so a redirect could disclose that payload to a different origin. This transport always
/// refuses redirects. Primes need status only. A movie file choice reads one bounded manifest.
final class TorrentCreateTransport: @unchecked Sendable {
    static let shared = TorrentCreateTransport()
    // A trickle can extend a request's idle timeout. Bound the whole manifest transfer as well.
    static let movieListing = TorrentCreateTransport(resourceTimeout: 15)
    static let magnetListing = TorrentCreateTransport(resourceTimeout: 75)

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private let session: URLSession

    init(configuration: URLSessionConfiguration = .ephemeral, resourceTimeout: TimeInterval? = nil) {
        if let resourceTimeout { configuration.timeoutIntervalForResource = resourceTimeout }
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        session = URLSession(
            configuration: configuration,
            delegate: NoRedirectDelegate(),
            delegateQueue: nil
        )
    }

    deinit {
        session.invalidateAndCancel()
    }

    enum ListingFailure: Int, LocalizedError {
        case invalid = 422
        case busy = 503
        case timedOut = 504

        var errorDescription: String? {
            switch self {
            case .invalid: return String(localized: "The server could not verify this source. Choose another source.")
            case .busy: return String(localized: "The server is busy. Select the source to retry.")
            case .timedOut: return String(localized: "The server took too long to find the files. Select the source to retry.")
            }
        }
    }

    /// Only an explicit unindexed movie selection consumes the response. Reject redirects before reading
    /// bytes, including responses without a length or with a compressed body.
    func movieFiles(url: URL, jsonBody: Data, timeout: TimeInterval = 15,
                    isolation: isolated (any Actor)? = nil) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = jsonBody
        try Task.checkCancellation()
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.url == url else { throw URLError(.badServerResponse) }
        if [404, 405, 501].contains(http.statusCode) { throw URLError(.unsupportedURL) }
        if let failure = ListingFailure(rawValue: http.statusCode) { throw failure }
        let limit = 1_048_576
        guard http.statusCode == 200, http.expectedContentLength <= limit else { throw URLError(.badServerResponse) }
        return try await Self.readManifest(bytes, limit: limit)
    }

    /// Keep per-byte processing off the UI actor after the admitted POST.
    private static func readManifest(_ bytes: URLSession.AsyncBytes, limit: Int) async throws -> Data {
        var result = Data()
        for try await byte in bytes {
            guard result.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            if result.count.isMultiple(of: 4096) { try Task.checkCancellation() }
            result.append(byte)
        }
        try Task.checkCancellation()
        guard !result.isEmpty else { throw URLError(.zeroByteResource) }
        return result
    }

    /// Returns the exact status from the original endpoint. Redirects therefore remain 30x and fail the
    /// caller's normal 2xx gate. `bytes(for:)` exposes headers without buffering the body; the task is canceled
    /// immediately after the status is captured.
    func create(url: URL, jsonBody: Data, timeout: TimeInterval = 15) async throws -> Int {
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = jsonBody
        request.timeoutInterval = timeout

        let (bytes, response) = try await session.bytes(for: request)
        return try await withTaskCancellationHandler {
            defer { bytes.task.cancel() }
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            return http.statusCode
        } onCancel: {
            bytes.task.cancel()
        }
    }
}

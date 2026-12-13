import Foundation

/// One isolated task per request. Even a same-origin redirect must not replay
/// the poll secret or an authenticated request against another instance.
final class NextcloudTVWire: NSObject, URLSessionTaskDelegate {
    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        config.waitsForConnectivity = false
        return config
    }

    static func send(_ request: URLRequest, limit: Int) async throws -> NextcloudTVSession.Reply {
        let session = URLSession(configuration: configuration(), delegate: NextcloudTVWire(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, let url = http.url,
                  url.absoluteString == request.url?.absoluteString, http.expectedContentLength <= Int64(limit),
                  !(300...399).contains(http.statusCode) else { throw URLError(.badServerResponse) }
            var data = Data()
            for try await byte in bytes {
                try Task.checkCancellation()
                guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
                data.append(byte)
            }
            return .init(url: url, status: http.statusCode, data: data)
        } onCancel: {
            session.invalidateAndCancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        Self.challenge(challenge.protectionSpace.authenticationMethod)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        Self.challenge(challenge.protectionSpace.authenticationMethod)
    }

    static func challenge(_ method: String) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        (method == NSURLAuthenticationMethodServerTrust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }
}

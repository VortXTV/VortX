import Foundation

enum ServerOriginalFailure: Error { case expired, denied, changed, storage, unavailable }

extension ServerOriginal {
    /// The caller owns a fresh private staging path, never an existing download.
    func transfer(to staging: URL, current: @escaping @MainActor @Sendable () -> Bool,
                  progress: @escaping @MainActor @Sendable (Int64) -> Void) async throws {
        for (index, request) in metadata.enumerated() {
            let data = try await ServerOriginalRead(request: request, current: current).run()
            guard matches(data, at: index) else { throw ServerOriginalFailure.changed }
        }
        _ = try await ServerOriginalRead(request: download, current: current, expected: bytes,
                                        destination: staging, progress: progress).run()
    }
}

/// A fresh ephemeral session has one request. Its serial delegate owns all mutable response and file state.
private final class ServerOriginalRead: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let request: URLRequest
    private let current: @MainActor @Sendable () -> Bool
    private let expected: Int64?
    private let destination: URL?
    private let progress: @MainActor @Sendable (Int64) -> Void
    private let result = AsyncThrowingStream<Data, Error>.makeStream()
    private var accepted = false
    private var received: Int64 = 0
    private var nextProgress: Int64 = 0
    private var buffer = Data()
    private var output: FileHandle?
    private var failure: ServerOriginalFailure?

    init(request: URLRequest, current: @escaping @MainActor @Sendable () -> Bool, expected: Int64? = nil,
         destination: URL? = nil, progress: @escaping @MainActor @Sendable (Int64) -> Void = { _ in }) {
        self.request = request
        self.current = current
        self.expected = expected
        self.destination = destination
        self.progress = progress
    }

    func run() async throws -> Data {
        try Task.checkCancellation()
        guard await current() else { throw CancellationError() }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForResource = expected == nil ? 30 : 86_400
        #if SERVER_ORIGINAL_FIXTURES
        config.protocolClasses = [ServerOriginalFixture.self]
        #endif
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request)
        // The owner can retire during session construction. No suspension between recheck and open.
        try await MainActor.run {
            try Task.checkCancellation()
            guard current() else { throw CancellationError() }
            task.resume()
        }
        var iterator = result.stream.makeAsyncIterator()
        guard let value = try await iterator.next(), !Task.isCancelled, await current() else { throw CancellationError() }
        return value
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        failure = .changed
        completionHandler(nil)
        task.cancel()
        result.continuation.finish(throwing: ServerOriginalFailure.changed)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard !accepted, failure == nil, let http = response as? HTTPURLResponse,
              http.url?.absoluteString == request.url?.absoluteString,
              dataTask.currentRequest?.url?.absoluteString == request.url?.absoluteString,
              http.statusCode == 200, http.value(forHTTPHeaderField: "Content-Range") == nil,
              (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity"
        else {
            switch (response as? HTTPURLResponse)?.statusCode {
            case 401: failure = .expired
            case 403: failure = .denied
            default: failure = .changed
            }
            completionHandler(.cancel)
            return
        }
        if let expected, let destination {
            let type = http.value(forHTTPHeaderField: "Content-Type")?.lowercased()
                .split(separator: ";").first.map(String.init)
            guard http.value(forHTTPHeaderField: "Content-Length") == String(expected),
                  type == "application/octet-stream" || (type?.hasPrefix("video/") == true && type?.contains(",") == false),
                  http.expectedContentLength == expected else {
                failure = .changed
                completionHandler(.cancel)
                return
            }
            do {
                try Data().write(to: destination, options: .withoutOverwriting)
                output = try FileHandle(forWritingTo: destination)
            } catch {
                failure = .storage
                completionHandler(.cancel)
                return
            }
        } else if http.expectedContentLength > Int64(ServerOriginal.metadataLimit) {
            failure = .changed
            completionHandler(.cancel)
            return
        }
        accepted = true
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard accepted, failure == nil, Int64(data.count) <= (expected ?? Int64(ServerOriginal.metadataLimit)) - received else {
            failure = .changed
            dataTask.cancel()
            return
        }
        received += Int64(data.count)
        guard let output else { buffer.append(data); return }
        if buffer.count < 64 { buffer.append(data.prefix(64 - buffer.count)) }
        do { try output.write(contentsOf: data) }
        catch { failure = .storage; dataTask.cancel(); return }
        if received >= nextProgress {
            nextProgress = received + 1_048_576
            Task { @MainActor [progress, current, received] in
                if current() { progress(received) } else { dataTask.cancel() }
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        do { try output?.close() } catch { failure = .storage }
        output = nil
        if let failure { result.continuation.finish(throwing: failure); return }
        guard accepted, error == nil else { result.continuation.finish(throwing: ServerOriginalFailure.unavailable); return }
        if let expected {
            let head = String(decoding: buffer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard received == expected, !["<", "{", "[", "#ext"].contains(where: head.hasPrefix) else {
                result.continuation.finish(throwing: ServerOriginalFailure.changed)
                return
            }
        }
        result.continuation.yield(buffer)
        result.continuation.finish()
    }
}

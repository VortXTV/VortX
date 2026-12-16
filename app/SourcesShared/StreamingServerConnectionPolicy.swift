import Foundation

/// Test, Save & Use, and active-server status must recognize the same endpoint and server contract.
enum StreamingServerConnectionPolicy {
    static let timeoutSeconds: TimeInterval = 6
    private static let settingsLimit = 64 * 1024

    /// The monitor, a saved address and a server restart can all refresh one Settings badge.
    final class StatusOwner {
        @MainActor private var generation: UInt64 = 0

        @MainActor @discardableResult
        func refresh(current: () -> Bool, check: @MainActor () async -> Bool, publish: (Bool) -> Void) async -> Bool {
            guard !Task.isCancelled, current() else { return false }
            generation &+= 1
            let ticket = generation
            let online = await check()
            guard !Task.isCancelled, ticket == generation, current() else { return false }
            publish(online)
            return online
        }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = timeoutSeconds
        return URLSession(configuration: config)
    }()

    static func accepts(_ response: URLResponse, for request: URLRequest) -> Bool {
        guard let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200 && http.url == request.url
    }

    /// Both the settings and transfer samplers must observe the requested listener itself.
    /// Bound bytes as they arrive, including responses with no length or a compressed body.
    /// Retain a download owner's isolation from its final admission check to the URLSession call.
    static func read(_ request: URLRequest, limit: Int, session: URLSession = session,
                     isolation: isolated (any Actor)? = nil) async -> Data? {
        guard !Task.isCancelled else { return nil }
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirect())
            defer { bytes.task.cancel() }
            guard accepts(response, for: request), response.expectedContentLength <= limit else { return nil }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit, !Task.isCancelled else { return nil }
                data.append(byte)
            }
            return Task.isCancelled ? nil : data
        } catch { return nil }
    }

    static func probe(_ request: URLRequest, session: URLSession = session,
                      current: @Sendable () -> Bool = { true }) async -> Bool {
        guard current(), let data = await read(request, limit: settingsLimit, session: session),
              accepts(statusCode: 200, body: data) else { return false }
        return !Task.isCancelled && current()
    }

    static func normalizedBase(_ raw: String?) -> String? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        if !value.contains("://") { value = "http://" + value }
        while value.hasSuffix("/") { value.removeLast() }
        guard let components = URLComponents(string: value),
              ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
              let host = components.host, !host.isEmpty,
              components.query == nil, components.fragment == nil,
              components.url != nil else { return nil }
        return value
    }

    static func accepts(statusCode: Int, body: Data) -> Bool {
        guard statusCode == 200, body.count <= settingsLimit,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              object["values"] is [String: Any] else { return false }
        return true
    }
}

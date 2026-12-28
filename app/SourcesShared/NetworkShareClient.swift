import Foundation
import os

enum NetworkShareError: Error, Equatable, Sendable {
    case invalidAddress
    case unauthorized
    case notAShare
    case unreachable
    case redirectedAway
    case credentialStorage

    var message: String {
        switch self {
        case .invalidAddress: return String(localized: "Enter an http:// or https:// address, like 192.168.1.20:5005/video.")
        case .unauthorized: return String(localized: "The share refused that username or password.")
        case .notAShare: return String(localized: "That address answered, but not with a WebDAV share or a folder listing.")
        case .unreachable: return String(localized: "Couldn't reach the share. Check the address and that this device is on the same network.")
        case .redirectedAway: return String(localized: "The share sent this video to another address, so VortX won't send your login there.")
        case .credentialStorage: return String(localized: "Couldn't save the password securely on this device.")
        }
    }
}

/// Talks to a share over HTTP. Foundation only, so it is tested against a live local server.
///
/// The login travels only in an Authorization header and only to URLs inside the share's root
/// (`NetworkSharePolicy.headers`). A redirect anywhere else is refused, so a misconfigured or hostile server
/// cannot bounce the request, or the password, to another host.
enum NetworkShareClient {
    struct Login: Sendable {
        let username: String
        let password: String
    }

    /// WebDAV when the root answers PROPFIND with a multistatus body, else a web folder when it serves a
    /// listing. A refused login stops the check at once.
    static func detect(root: URL, login: Login) async throws -> NetworkShareKind {
        switch await propfind(root, root: root, login: login) {
        case .listing: return .webdav
        case .unauthorized: throw NetworkShareError.unauthorized
        case .unreachable: throw NetworkShareError.unreachable
        case .notAListing: break
        }
        switch await getIndex(root, root: root, login: login) {
        case .listing: return .http
        case .unauthorized: throw NetworkShareError.unauthorized
        case .unreachable: throw NetworkShareError.unreachable
        case .notAListing: throw NetworkShareError.notAShare
        }
    }

    /// The visible contents of `folder` (folders first, then videos).
    static func list(_ folder: URL, kind: NetworkShareKind, root: URL, login: Login) async throws -> [NetworkShareEntry] {
        try await directory(folder, kind: kind, root: root, login: login).visible
    }

    static func directory(_ folder: URL, kind: NetworkShareKind, root: URL, login: Login) async throws -> NetworkShareDirectory {
        let outcome = kind == .webdav
            ? await propfind(folder, root: root, login: login)
            : await getIndex(folder, root: root, login: login)
        switch outcome {
        case .listing(let entries, let direct): return NetworkShareDirectory(entries, direct: direct, location: folder)
        case .unauthorized: throw NetworkShareError.unauthorized
        case .unreachable: throw NetworkShareError.unreachable
        case .notAListing: throw NetworkShareError.notAShare
        }
    }

    /// A caption is one exact listing entry. It cannot delegate the read to
    /// another address, even within the same share. Read the decoded body under
    /// a hard cap even if the server omitted or understated Content-Length.
    static func readSubtitle(_ file: URL, beside video: URL, root: URL, login: Login,
                             permitted: @escaping @Sendable () -> Bool) async throws -> Data {
        guard !Task.isCancelled, permitted(), ["http", "https"].contains(root.scheme?.lowercased() ?? ""),
              NetworkSharePolicy.permitsSubtitle(file, beside: video, root: root) else {
            throw NetworkShareError.redirectedAway
        }
        return try await readSelectedFile(file, root: root, login: login,
                                          limit: NetworkSharePolicy.maxSubtitleBytes, permitted: permitted)
    }

    static func readMusic(_ entry: NetworkMusicFile, login: Login, maxBytes: Int,
                          permitted: @escaping @Sendable () -> Bool) async throws -> Data {
        guard let root = entry.share.rootURL, root.scheme?.lowercased() == "https", maxBytes > 0,
              NetworkSharePolicy.isInside(entry.url, root: root) else { throw NetworkShareError.invalidAddress }
        return try await readSelectedFile(entry.url, root: root, login: login, limit: maxBytes, permitted: permitted)
    }

    private static func readSelectedFile(_ file: URL, root: URL, login: Login, limit: Int,
                                         permitted: @escaping @Sendable () -> Bool) async throws -> Data {
        var get = request(file, root: root, login: login)
        get.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 20
        let reader = URLSession(configuration: configuration)
        defer { reader.invalidateAndCancel() }
        guard !Task.isCancelled, permitted() else { throw CancellationError() }
        let (bytes, response) = try await reader.bytes(for: get, delegate: NoFileRedirect())
        defer { bytes.task.cancel() }
        guard permitted(), let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.absoluteString == file.absoluteString, http.expectedContentLength <= Int64(limit),
              http.value(forHTTPHeaderField: "Content-Range") == nil else { throw NetworkShareError.unreachable }
        var data = Data()
        for try await byte in bytes {
            if data.count.isMultiple(of: 16_384), Task.isCancelled || !permitted() { throw CancellationError() }
            guard data.count < limit else { throw NetworkShareError.unreachable }
            data.append(byte)
        }
        guard !Task.isCancelled, permitted(), !data.isEmpty else { throw NetworkShareError.unreachable }
        return data
    }

    private final class NoFileRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    /// The address a player should open for `file`. The server's redirects are followed here, within the share
    /// only, so the player starts at the final address and never carries the login to another host. HEAD is
    /// tried first; a server that refuses it gets a one-byte ranged GET, read no further than its headers.
    static func resolveForPlayback(_ file: URL, root: URL, login: Login) async throws -> URL {
        try await playbackRoute(file, root: root, login: login).url
    }

    static func playbackRoute(_ file: URL, root: URL, login: Login) async throws -> (url: URL, direct: Bool) {
        guard NetworkSharePolicy.isInside(file, root: root) else { throw NetworkShareError.redirectedAway }
        let redirects = RedirectGuard(root: root, login: login)
        var status = try await probe(file, method: "HEAD", redirects: redirects)
        if status.code == 405 || status.code == 501 {
            status = try await probe(file, method: "GET", redirects: redirects)
        }
        switch status.code {
        case 401, 403: throw NetworkShareError.unauthorized
        case 300..<400: throw NetworkShareError.redirectedAway
        case 200..<300:
            guard NetworkSharePolicy.isInside(status.url, root: root) else { throw NetworkShareError.redirectedAway }
            return (status.url, !redirects.didRedirect && status.url.absoluteString.utf8.elementsEqual(file.absoluteString.utf8))
        default: throw NetworkShareError.unreachable
        }
    }

    private static func probe(_ file: URL, method: String, redirects: RedirectGuard) async throws -> (code: Int, url: URL) {
        var request = request(file, root: redirects.root, login: redirects.login)
        request.httpMethod = method
        if method == "GET" { request.setValue("bytes=0-0", forHTTPHeaderField: "Range") }
        guard let (bytes, response) = try? await session.bytes(for: request, delegate: redirects),
              let http = response as? HTTPURLResponse, let final = http.url else { throw NetworkShareError.unreachable }
        bytes.task.cancel()   // headers are all this needs; never read a video body
        return (http.statusCode, final)
    }

    // MARK: - Requests

    /// Listings larger than this are refused rather than held in memory and parsed.
    private static let maxListingBytes = 8 * 1024 * 1024

    private enum Outcome {
        case listing([NetworkShareEntry], direct: Bool)
        case unauthorized
        case notAListing
        case unreachable
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    private static func propfind(_ folder: URL, root: URL, login: Login) async -> Outcome {
        var request = request(folder, root: root, login: login)
        request.httpMethod = "PROPFIND"
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = NetworkSharePolicy.propfindBody
        return await perform(request, root: root, login: login) { data, status in
            guard status == 207 else { return nil }
            return NetworkSharePolicy.parseWebDAV(data, directory: folder, root: root)
        }
    }

    private static func getIndex(_ folder: URL, root: URL, login: Login) async -> Outcome {
        var request = request(folder, root: root, login: login)
        request.httpMethod = "GET"
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        return await perform(request, root: root, login: login) { data, status in
            guard status == 200, let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1),
                  html.range(of: "<a ", options: .caseInsensitive) != nil else { return nil }
            return NetworkSharePolicy.parseHTMLIndex(html, directory: folder, root: root)
        }
    }

    private static func request(_ url: URL, root: URL, login: Login) -> URLRequest {
        var request = URLRequest(url: url)
        for (field, value) in NetworkSharePolicy.headers(for: url, root: root, username: login.username, password: login.password) {
            request.setValue(value, forHTTPHeaderField: field)
        }
        return request
    }

    private static func perform(_ request: URLRequest, root: URL, login: Login,
                                parse: (Data, Int) -> [NetworkShareEntry]?) async -> Outcome {
        let redirects = RedirectGuard(root: root, login: login)
        guard let (bytes, response) = try? await session.bytes(for: request, delegate: redirects),
              let http = response as? HTTPURLResponse else { return .unreachable }
        if http.statusCode == 401 || http.statusCode == 403 { bytes.task.cancel(); return .unauthorized }
        if http.expectedContentLength > Int64(maxListingBytes) { bytes.task.cancel(); return .notAListing }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count > maxListingBytes { bytes.task.cancel(); return .notAListing }
            }
        } catch { return .unreachable }
        guard let entries = parse(data, http.statusCode) else { return .notAListing }
        let direct = !redirects.didRedirect && http.value(forHTTPHeaderField: "Content-Range") == nil
            && http.url?.absoluteString.utf8.elementsEqual((request.url?.absoluteString ?? "").utf8) == true
            && !NetworkSharePolicy.hasRawMarker(data)
        return .listing(entries, direct: direct)
    }

    /// Follows a redirect only within the share's root, re-attaching the login itself rather than trusting
    /// whatever headers the redirect carried over.
    private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
        let root: URL
        let login: Login
        private let redirected = OSAllocatedUnfairLock(initialState: false)
        var didRedirect: Bool { redirected.withLock { $0 } }

        init(root: URL, login: Login) {
            self.root = root
            self.login = login
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            redirected.withLock { $0 = true }
            guard let url = request.url, NetworkSharePolicy.isInside(url, root: root) else { return nil }
            var next = request
            next.setValue(nil, forHTTPHeaderField: "Authorization")
            for (field, value) in NetworkSharePolicy.headers(for: url, root: root, username: login.username, password: login.password) {
                next.setValue(value, forHTTPHeaderField: field)
            }
            return next
        }
    }
}

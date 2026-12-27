import Darwin
import Foundation

/// A user-initiated read of a public JSON pack. The shared public-address
/// guard resolves before and after the request, without connection IP pinning.
enum SourceBadgeImport {
    #if os(iOS) || os(macOS)
    static func readFile(_ url: URL) throws -> Data {
        guard url.isFileURL, ["", "localhost"].contains(url.host ?? "") else { throw SourceBadgePack.Failure.unavailable }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .volumeIsLocalKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, info.volumeIsLocal == true else {
            throw SourceBadgePack.Failure.unavailable
        }
        let fd = url.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard fd >= 0 else { throw SourceBadgePack.Failure.unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var file = stat()
        guard fstat(fd, &file) == 0, file.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw SourceBadgePack.Failure.unavailable
        }
        let limit = SourceBadgePack.maximumBytes
        guard file.st_size <= limit else { throw SourceBadgePack.Failure.tooLarge }
        var data = Data()
        while let part = try handle.read(upToCount: limit + 1 - data.count), !part.isEmpty {
            data.append(part)
            guard data.count <= limit else { throw SourceBadgePack.Failure.tooLarge }
        }
        return data
    }
    #endif

    private final class Guard: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let trust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            completionHandler(trust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
        }
    }

    static func load(_ address: String, configuration supplied: URLSessionConfiguration? = nil,
                     addressCheck: @Sendable (URL) async -> Bool = { await AddonURLGuard.validate($0) == nil }) async throws -> Data {
        try Task.checkCancellation()
        guard address.utf8.count <= 2_048, let url = URL(string: address),
              url.scheme?.lowercased() == "https", url.host?.isEmpty == false, url.user == nil, url.password == nil,
              url.fragment == nil, url.query == nil, url.port == nil || url.port == 443,
              await addressCheck(url) else { throw SourceBadgePack.Failure.unavailable }
        try Task.checkCancellation()
        let config = supplied ?? .ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config, delegate: Guard(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpShouldHandleCookies = false
        request.setValue("application/json, text/plain", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.url == url, http.statusCode == 200,
              let mime = http.mimeType?.lowercased(), ["application/json", "text/plain"].contains(mime) else {
            throw SourceBadgePack.Failure.unavailable
        }
        let limit = SourceBadgePack.maximumBytes
        guard http.expectedContentLength <= Int64(limit) else { throw SourceBadgePack.Failure.tooLarge }
        var data = Data()
        for try await byte in bytes {
            if data.count.isMultiple(of: 4096) { try Task.checkCancellation() }
            guard data.count < limit else { throw SourceBadgePack.Failure.tooLarge }
            data.append(byte)
        }
        try Task.checkCancellation()
        guard await addressCheck(url) else { throw SourceBadgePack.Failure.unavailable }
        try Task.checkCancellation()
        return data
    }
}

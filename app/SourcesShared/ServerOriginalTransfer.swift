import Foundation
import CryptoKit
import Darwin

enum ServerOriginalFailure: Error {
    case expired, denied, changed, storage, unavailable
    case interrupted(ServerOriginalPartial.Proof)
}

extension ServerOriginal {
    static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Only a single bounded strong entity tag can establish continuity. It is never replayed or saved raw.
    static func validator(_ value: String?) -> String? {
        guard let value, (3...258).contains(value.utf8.count),
              value.utf8.first == 34, value.utf8.last == 34,
              value.utf8.dropFirst().dropLast().allSatisfy({ (33...126).contains($0) && $0 != 34 && $0 != 44 })
        else { return nil }
        return hex(SHA256.hash(data: Data(value.utf8)))
    }

    @discardableResult
    func transfer(to staging: URL, resume: ServerOriginalResume? = nil,
                  authorize: @escaping @MainActor @Sendable () -> Bool = { true },
                  current: @escaping @MainActor @Sendable () -> Bool,
                  progress: @escaping @MainActor @Sendable (Int64) -> Void) async throws -> ServerOriginalStamp {
        if let resume {
            guard supportsResume, resume.partial.received > 0, resume.partial.received < bytes else {
                throw ServerOriginalFailure.changed
            }
        }
        var revisions = [edition]
        for (index, request) in metadata.enumerated() {
            let data = try await ServerOriginalRead(request: request, current: current).run(authorize: authorize).data
            guard matches(data, at: index) else { throw ServerOriginalFailure.changed }
            if supportsResume {
                guard let tag = revisionWitness(data) else { throw ServerOriginalFailure.changed }
                revisions.append(tag)
            }
        }
        var request = download
        if let resume { request.setValue("bytes=\(resume.partial.received)-", forHTTPHeaderField: "Range") }
        let binding = supportsResume ? Self.hex(SHA256.hash(data: try JSONEncoder().encode(revisions))) : nil
        let result = try await ServerOriginalRead(request: request, current: current, expected: bytes,
                                                destination: staging, progress: progress, resume: resume,
                                                binding: binding).run(authorize: authorize)
        guard let file = result.file else { throw ServerOriginalFailure.changed }
        return file
    }
}

/// A fresh ephemeral session has one request. Its serial delegate owns all mutable response and file state.
final class ServerOriginalRead: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let request: URLRequest
    private let current: @MainActor @Sendable () -> Bool
    private var expected: Int64?
    private let onLength: (@MainActor @Sendable (Int64) -> Void)?
    private let destination: URL?
    private let progress: @MainActor @Sendable (Int64) -> Void
    struct Response: Sendable {
        let data: Data
        let file: ServerOriginalStamp?
    }
    private let result = AsyncThrowingStream<Response, Error>.makeStream()
    private let resume: ServerOriginalResume?
    private let binding: String?
    private var validator: String?
    private var receivedDigest = SHA256()
    private var accepted = false
    private var received: Int64 = 0
    private var nextProgress: Int64 = 0
    private var buffer = Data()
    private var output: FileHandle?
    private var failure: ServerOriginalFailure?

    init(request: URLRequest, current: @escaping @MainActor @Sendable () -> Bool, expected: Int64? = nil,
         destination: URL? = nil, progress: @escaping @MainActor @Sendable (Int64) -> Void = { _ in },
         resume: ServerOriginalResume? = nil, binding: String? = nil,
         onLength: (@MainActor @Sendable (Int64) -> Void)? = nil) {
        self.onLength = onLength
        self.resume = resume
        self.binding = binding
        self.request = request
        self.current = current
        self.expected = expected
        self.destination = destination
        self.progress = progress
    }

    private func create(_ destination: URL) throws -> FileHandle {
        let fd = open(destination.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ServerOriginalFailure.storage }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private func append(_ data: Data, to output: FileHandle) throws {
        do { try output.write(contentsOf: data) } catch { throw ServerOriginalFailure.storage }
        if binding != nil { receivedDigest.update(data: data) }
        if buffer.count < 64 { buffer.append(data.prefix(64 - buffer.count)) }
        received += Int64(data.count)
    }

    // Never write to a parked prefix. Verify it while copying into a new, private staging
    // file off the main actor, then keep that descriptor open through the exact suffix.
    private func restore(_ resume: ServerOriginalResume, to destination: URL) async throws {
        let proof = resume.partial.proof
        let fd = open(resume.source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw ServerOriginalFailure.changed }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        guard ServerOriginalStamp(resume.source, handle: input) == proof.file else { throw ServerOriginalFailure.changed }
        let fresh = try create(destination)
        while received < proof.file.bytes {
            try Task.checkCancellation()
            guard let chunk = try input.read(upToCount: Int(min(1_048_576, proof.file.bytes - received))),
                  !chunk.isEmpty else { throw ServerOriginalFailure.changed }
            guard await current() else { throw CancellationError() }
            try append(chunk, to: fresh)
        }
        guard ServerOriginalStamp(resume.source, handle: input) == proof.file,
              ServerOriginal.hex(receivedDigest.finalize()) == proof.prefix else { throw ServerOriginalFailure.changed }
        output = fresh
    }

    func run(authorize: @MainActor @Sendable () -> Bool) async throws -> Response {
        try Task.checkCancellation()
        guard await current() else { throw CancellationError() }
        if let resume, let destination { try await restore(resume, to: destination) }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForResource = destination == nil ? 30 : 86_400
        #if SERVER_ORIGINAL_FIXTURES
        config.protocolClasses = [ServerOriginalFixture.self]
        #endif
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request)
        // The owner can retire during session construction. No suspension between recheck and open.
        try await MainActor.run {
            try Task.checkCancellation()
            guard current(), authorize() else { throw CancellationError() }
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
              http.statusCode == (resume == nil ? 200 : 206),
              resume != nil || http.value(forHTTPHeaderField: "Content-Range") == nil,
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
        if let onLength, let destination {
            let bytes = http.expectedContentLength
            guard bytes > 0, bytes <= Int64.max / 2, expected == nil || expected == bytes,
                  http.value(forHTTPHeaderField: "Transfer-Encoding") == nil else {
                failure = .changed
                completionHandler(.cancel)
                return
            }
            let path = destination.deletingLastPathComponent().path
            guard let volume = try? FileManager.default.attributesOfFileSystem(forPath: path),
                  let free = (volume[.systemFreeSize] as? NSNumber)?.int64Value,
                  bytes <= free - 200 * 1024 * 1024 else {
                failure = .storage
                completionHandler(.cancel)
                return
            }
            expected = bytes
            Task { @MainActor [current] in if current() { onLength(bytes) } }
        }
        if let expected, let destination {
            let type = http.value(forHTTPHeaderField: "Content-Type")?.lowercased()
                .split(separator: ";").first.map(String.init)
            if let binding, let tag = ServerOriginal.validator(http.value(forHTTPHeaderField: "ETag")) {
                validator = ServerOriginal.hex(SHA256.hash(data: Data((binding + tag).utf8)))
            }
            if let resume {
                // The response must cover exactly the missing suffix. A 200 requires a separate Start Over.
                guard validator == resume.partial.proof.validator, received == resume.partial.received,
                      http.value(forHTTPHeaderField: "Content-Range") == "bytes \(received)-\(expected - 1)/\(expected)",
                      dataTask.currentRequest?.value(forHTTPHeaderField: "Range") == "bytes=\(received)-",
                      ServerOriginalStamp(resume.source) == resume.partial.proof.file else {
                    failure = .changed
                    completionHandler(.cancel)
                    return
                }
            }
            guard http.value(forHTTPHeaderField: "Content-Length") == String(expected - received),
                  type == "application/octet-stream" || (type?.hasPrefix("video/") == true && type?.contains(",") == false),
                  http.expectedContentLength == expected - received else {
                failure = .changed
                completionHandler(.cancel)
                return
            }
            do {
                if output == nil { output = try create(destination) }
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
        guard let output else {
            received += Int64(data.count)
            buffer.append(data)
            return
        }
        // Delegate callbacks use their own serial queue. Check the live owner before every
        // file write, independently of the less frequent progress notifications.
        let permitted = Thread.isMainThread ? MainActor.assumeIsolated { current() } : DispatchQueue.main.sync { current() }
        guard permitted, dataTask.state != .canceling else {
            failure = .unavailable
            dataTask.cancel()
            return
        }
        do { try append(data, to: output) }
        catch { failure = .storage; dataTask.cancel(); return }
        if received >= nextProgress {
            nextProgress = received + 1_048_576
            Task { @MainActor [progress, current, received] in
                if current() { progress(received) } else { dataTask.cancel() }
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let file = destination.flatMap { ServerOriginalStamp($0, handle: output) }
        do { try output?.close() } catch { failure = .storage }
        output = nil
        if let failure { result.continuation.finish(throwing: failure); return }
        if let expected {
            let head = String(decoding: buffer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard accepted, let file, file.bytes == received, !["<", "{", "[", "#ext"].contains(where: head.hasPrefix) else {
                result.continuation.finish(throwing: ServerOriginalFailure.changed)
                return
            }
            if let error = error as? URLError, [.networkConnectionLost, .timedOut, .notConnectedToInternet].contains(error.code),
               let validator, received > (resume?.partial.received ?? 0), received < expected {
                let proof = ServerOriginalPartial.Proof(file: file, validator: validator, prefix: ServerOriginal.hex(receivedDigest.finalize()))
                result.continuation.finish(throwing: ServerOriginalFailure.interrupted(proof))
                return
            }
            if error == nil, received != expected {
                result.continuation.finish(throwing: ServerOriginalFailure.changed)
                return
            }
        }
        guard accepted, error == nil else { result.continuation.finish(throwing: ServerOriginalFailure.unavailable); return }
        result.continuation.yield(Response(data: buffer, file: file))
        result.continuation.finish()
    }
}

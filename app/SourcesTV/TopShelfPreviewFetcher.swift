import AVFoundation
import Foundation

/// Runs in the host only. A direct trailer admitted for the focused poster is the only input.
/// Never pass the provider address, a resolver, a playlist or a sidecar to the system shelf.
enum TopShelfPreviewFetcher {
    typealias Preview = TopShelfSnapshot.Preview

    /// Owns the URLSession task across the cancellation handler and the async stream. A task can be
    /// canceled before `install` runs, so installation observes that state and cancels immediately.
    private final class TaskBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionDataTask?
        private var canceled = false

        func install(_ task: URLSessionDataTask) {
            lock.lock()
            let cancel = canceled
            if !cancel { self.task = task }
            lock.unlock()
            if cancel { task.cancel() }
        }

        func cancel() {
            lock.lock()
            canceled = true
            let task = self.task
            self.task = nil
            lock.unlock()
            task?.cancel()
        }
    }

    /// The provider must allow a cached copy. A shared-cache directive alone does not authorise one.
    static func receipt(for response: HTTPURLResponse, source: URL, now: Date) -> Preview? {
        guard response.statusCode == 200, response.url == source,
              ["video/mp4", "video/x-m4v"].contains(response.mimeType?.lowercased() ?? ""),
              (1...Int64(Preview.maximumBytes)).contains(response.expectedContentLength),
              response.value(forHTTPHeaderField: "Content-Range") == nil,
              response.value(forHTTPHeaderField: "Set-Cookie") == nil,
              (response.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity",
              let policy = response.value(forHTTPHeaderField: "Cache-Control") else { return nil }
        var lifetime: Int?
        for part in policy.lowercased().split(separator: ",") {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            switch pair.first {
            case "no-cache", "no-store", "private": return nil
            case "max-age":
                guard lifetime == nil, pair.count == 2, let seconds = Int(pair[1]), seconds > 0 else { return nil }
                lifetime = seconds
            default: break
            }
        }
        guard let lifetime, let age = Int(response.value(forHTTPHeaderField: "Age") ?? "0"),
              age >= 0, age < lifetime else { return nil }
        return Preview(generation: UUID(), bytes: Int(response.expectedContentLength),
                       expires: Int(now.timeIntervalSince1970) + min(lifetime - age, Preview.lifetime))
    }

    /// Validate only the finished, self-contained local movie. An HLS body with a movie suffix must never
    /// reach AVFoundation. Require audio in the same file and reject protected, portrait or full-length video.
    static func playable(_ file: URL) async -> Bool {
        guard file.isFileURL, let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 12), header.count == 12,
              header[4..<8].elementsEqual("ftyp".utf8), !Task.isCancelled else { return false }
        let asset = AVURLAsset(url: file, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        do {
            let (playable, protected, duration) = try await asset.load(.isPlayable, .hasProtectedContent, .duration)
            guard playable, !protected, duration.isNumeric, (3...300).contains(duration.seconds),
                  let video = try await asset.loadTracks(withMediaType: .video).first,
                  let audio = try await asset.loadTracks(withMediaType: .audio).first else { return false }
            let (size, transform, span) = try await video.load(.naturalSize, .preferredTransform, .timeRange)
            let picture = size.applying(transform)
            let audioSpan = try await audio.load(.timeRange)
            return !Task.isCancelled && abs(picture.width) > abs(picture.height)
                && abs(picture.height) >= 360 && abs(picture.width) <= 1920
                && span.duration.seconds >= duration.seconds - 1 && audioSpan.duration.seconds >= duration.seconds - 1
        } catch { return false }
    }

    /// URLSession delivers these callbacks serially on its own operation queue. Stop before writing any
    /// unexpected bytes, even with a lying Content-Length. Nothing in the group is touched during transfer.
    private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let source: URL
        let output: FileHandle
        let completion: AsyncStream<Preview>.Continuation
        private var expected: Preview?
        private var written = 0
        private var closed = false

        init(source: URL, output: FileHandle, completion: AsyncStream<Preview>.Continuation) {
            self.source = source
            self.output = output
            self.completion = completion
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            expected = (response as? HTTPURLResponse).flatMap { receipt(for: $0, source: source, now: Date()) }
            completionHandler(expected == nil ? .cancel : .allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard let expected, data.count <= expected.bytes - written else {
                self.expected = nil
                dataTask.cancel()
                return
            }
            do {
                try output.write(contentsOf: data)
                written += data.count
            } catch {
                self.expected = nil
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard !closed else { return }
            closed = true
            defer { completion.finish() }
            do { try output.close() } catch { return }
            if error == nil, let expected, written == expected.bytes { completion.yield(expected) }
        }
    }

    /// Source is the unmodified, credential-free direct URL from TrailerRequest, rechecked for a public
    /// address by the caller just before transfer. The app owns exactly one low-priority task at a time.
    static func fetch(_ source: URL, to temporary: URL, testProtocol: URLProtocol.Type? = nil) async -> Preview? {
        guard !Task.isCancelled, source.scheme == "https", source.host != nil,
              source.user == nil, source.password == nil, source.query == nil, source.fragment == nil,
              ["mp4", "m4v"].contains(source.pathExtension.lowercased()),
              FileManager.default.createFile(atPath: temporary.path, contents: nil),
              let output = try? FileHandle(forWritingTo: temporary) else { return nil }
        let result = AsyncStream<Preview>.makeStream()
        let receiver = Receiver(source: source, output: output, completion: result.continuation)
        let config = URLSessionConfiguration.ephemeral
        if let testProtocol { config.protocolClasses = [testProtocol] }
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 20
        config.networkServiceType = .background
        let session = URLSession(configuration: config, delegate: receiver, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: source)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("video/mp4,video/x-m4v", forHTTPHeaderField: "Accept")
        let task = session.dataTask(with: request)
        task.priority = URLSessionTask.lowPriority
        let taskBox = TaskBox()
        return await withTaskCancellationHandler(operation: {
            taskBox.install(task)
            task.resume()
            for await preview in result.stream {
                guard !Task.isCancelled, await playable(temporary) else { return nil }
                return preview
            }
            return nil
        }, onCancel: {
            taskBox.cancel()
        })
    }
}

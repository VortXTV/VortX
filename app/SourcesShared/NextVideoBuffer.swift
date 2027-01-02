import Foundation
import os

/// A one-load handoff from an owned opening to a local player or remuxer.
/// No caller can construct one from an arbitrary final URL or HLS playlist.
@MainActor
final class NextVideoInput {
    private let source: URL
    fileprivate let url: URL
    private let directMP4: Bool
    private let hasEBMLHeader: Bool
    private(set) var adopted = false
    private var directMount = false
    private var current: (@MainActor () -> Bool)?
    private var mayClaim: (@MainActor (NextVideoInput) -> Bool)?

    fileprivate init(source: URL, url: URL, directMP4: Bool, hasEBMLHeader: Bool,
                     current: @escaping @MainActor () -> Bool,
                     mayClaim: @escaping @MainActor (NextVideoInput) -> Bool) {
        self.source = source
        self.url = url
        self.directMP4 = directMP4
        self.hasEBMLHeader = hasEBMLHeader
        self.current = current
        self.mayClaim = mayClaim
    }

    enum Remux { case plain, dolbyVision }

    func take(source: URL, headers: [String: String]?, live: Bool, audioSidecar: URL?,
              remux: Remux, localMount: Bool) -> URL? {
        guard localMount else { return nil }
        // A mislabeled MP4 must go through the original route. The remuxer still probes the DV tracks.
        if remux == .dolbyVision {
            guard source.pathExtension.lowercased() == "mkv", hasEBMLHeader else { return nil }
        }
        return claim(source: source, headers: headers, live: live, audioSidecar: audioSidecar)
    }

    func takeForAether(active: Bool, source: URL, headers: [String: String]?, live: Bool,
                       audioSidecar: URL?) -> URL? {
        guard active else { return nil }
        return claim(source: source, headers: headers, live: live, audioSidecar: audioSidecar)
    }

    func takeForDirectMovie(source: URL, headers: [String: String]?, live: Bool, audioSidecar: URL?,
                            localMount: Bool) -> URL? {
        guard localMount, directMP4,
              let transport = claim(source: source, headers: headers, live: live, audioSidecar: audioSidecar)
        else { return nil }
        directMount = true
        return transport
    }

    func ownsDirectMovie(source: URL?, transport: URL) -> Bool {
        directMount && source == self.source && transport == url && current?() == true
    }

    private func claim(source: URL, headers: [String: String]?, live: Bool, audioSidecar: URL?) -> URL? {
        guard !adopted, source == self.source, headers?.isEmpty ?? true, !live, audioSidecar == nil else { return nil }
        // An engine may still hold this object after a newer opening or profile took over.
        let permits = mayClaim
        mayClaim = nil
        guard permits?(self) == true else { return nil }
        adopted = true
        return url
    }

    // A seek or audio change can remount inside AVPlayer without going through the screen.
    func retire() {
        mayClaim = nil
        current = nil
        #if !CINEMA_UI_SMOKE_RENDERER
        if adopted { CommunityStreamGateway.shared.retireBufferedFile(url) }
        #endif
    }
}

enum VideoDelivery {
    // A redirect may resolve to a signed CDN link with a shorter lifetime
    // than its parent. Never start with cached bytes we know cannot continue.
    static func expiry(_ url: URL) -> Date? {
        let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return fields.compactMap { item -> Date? in
            let name = item.name.lowercased()
            switch name {
            case "expires", "expire", "expiry", "exp", "e":
                guard let value = item.value, let stamp = Int64(value), stamp > 0 else { return .distantPast }
                // Add-ons also use e for an episode number. Skip only that field before
                // comparing deadlines so it cannot hide an expiry elsewhere in the URL.
                if name == "e", stamp <= 999_999 { return nil }
                return Date(timeIntervalSince1970: stamp > 10_000_000_000 ? Double(stamp) / 1000 : Double(stamp))
            case "x-amz-expires", "x-goog-expires":
                let key = name == "x-amz-expires" ? "x-amz-date" : "x-goog-date"
                let times = fields.filter { $0.name.lowercased() == key }
                let parser = DateFormatter()
                parser.locale = Locale(identifier: "en_US_POSIX")
                parser.timeZone = TimeZone(secondsFromGMT: 0)
                parser.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
                guard let value = item.value, let lifetime = Int(value), (1...604800).contains(lifetime),
                      times.count == 1, let raw = times[0].value, raw.utf8.count == 16,
                      let issued = parser.date(from: raw) else { return .distantPast }
                return issued.addingTimeInterval(TimeInterval(lifetime))
            default: return nil
            }
        }.min()
    }
}

typealias NextVideoLocationCheck = @Sendable (URL) throws -> Bool

/// Keep the installed add-on out of the video read path. Its endpoints can
/// perform work even if they end in a video filename. Holding an action until
/// play is different from finding a redirect to another episode.
enum NextVideoReadPolicy {
    struct Deferred: Error {}
    enum Conflict: String, Error { case query, folder, filename, unknown }

    /// Only the original address can pass. After a refusal, identify the
    /// conflicting field locally without recording any part of the address.
    static func checkEpisode(_ url: URL, permits: (URL) -> Bool) throws -> Bool {
        if permits(url) { return true }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw Conflict.unknown }
        if parts.query != nil {
            parts.query = nil
            if let pathOnly = parts.url, permits(pathOnly) { throw Conflict.query }
        }
        guard let leaf = parts.percentEncodedPath.split(separator: "/").last else { throw Conflict.unknown }
        parts.percentEncodedPath = "/" + leaf
        guard let file = parts.url else { throw Conflict.unknown }
        throw permits(file) ? Conflict.folder : Conflict.filename
    }

    static func requireIndependentDelivery(_ destination: URL, addonBase: String?) throws {
        func host(_ url: URL) -> String? {
            url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        }
        guard let addonBase, let base = URL(string: addonBase),
              let installed = host(base), !installed.isEmpty,
              let delivery = host(destination), !delivery.isEmpty, installed != delivery,
              let target = URLComponents(url: destination, resolvingAgainstBaseURL: false),
              let baseParts = URLComponents(url: base, resolvingAgainstBaseURL: false)
        else { throw Deferred() }
        // A configured route can also be mirrored on a second host. Never log
        // or retain the configured URL or its components in the buffered file.
        var parts = Set(target.path.split(separator: "/"))
        for item in target.queryItems ?? [] {
            if let value = item.value {
                parts.insert(Substring(value))
                parts.formUnion(value.split(separator: "/"))
            }
        }
        for segment in baseParts.path.split(separator: "/") where segment != "manifest.json" {
            if parts.contains(segment) { throw Deferred() }
        }
        for item in baseParts.queryItems ?? [] {
            if let value = item.value, !value.isEmpty, parts.contains(Substring(value)) { throw Deferred() }
        }
    }
}

/// An add-on can rename a row without changing its URL. Scope the exclusion to
/// one in-player resolver task so a manual selection keeps the complete list.
enum EpisodeRedirectVeto {
    @TaskLocal static var resolving: Set<URL> = []

    static func permits(_ raw: String?, excluding conflicts: Set<URL>) -> Bool {
        guard !conflicts.isEmpty, let raw, let url = URL(string: raw) else { return true }
        return !conflicts.contains(url)
    }
}

#if CINEMA_UI_SMOKE_RENDERER
// The offline screenshot target excludes every live network path.
@MainActor
final class NextVideoPreloader {
    struct Key { let episode: String; let generation: Int; let source: URL }
    struct Ready {}
    init(maxAge: TimeInterval) {}
    func needsSignedRenewal(_ key: Key, preparedAt: Date?, position: Double, duration: Double) -> Bool { false }
    func canUseSource(_ key: Key) -> Bool { true }
    func conflictingSource(episode: String, generation: Int) -> URL? { nil }
    func allowReplacement(for key: Key, with source: URL) -> Bool { false }
    func beginAdvance(episode: String, generation: Int) -> Set<URL> { [] }
    func rejectedSources(episode: String?) -> Set<URL> { [] }
    func clearRejectedSource() {}
    func update(_ key: Key, position: Double, duration: Double, eligible: Bool, expectedSize: Int64?,
                permitsMediaLocation: NextVideoLocationCheck, onConflict: () -> Void,
                authorized: () -> Bool, allow: () -> Bool, current: () -> Bool) {}
    func take(_ key: Key?) -> Ready? { nil }
    func open(_ ready: Ready?, episode: String, source: URL) -> URL? { nil }
    func openingInput(matching transport: URL?) -> NextVideoInput? { nil }
    func didLoad(_ url: URL?) {}
    func pauseSpeculation() {}
    func invalidate() {}
    func discardOpening() {}
    func stop() {}
}
#else

/// A bounded, seekable opening for one progressive video. The chosen add-on URL
/// remains the playback identity. The player receives only an ephemeral local URL.
final class NextVideoBuffer: Sendable {
    typealias Stream = CommunityStreamGateway.StreamOperation
    typealias Current = @Sendable () async -> Bool
    private typealias Head = PinnedHTTPClient.ResponseHead
    private typealias Sink = @Sendable (Data) async throws -> Void
    private enum Refusal: Error { case invalid, expired, redirect(String) }
    private enum DeliveryFailure: String, Error {
        case status, mediaType, range, size, validator, changed, body, container, destination
    }

    // Never log an error description, location, validator, provider or file name.
    static func failureReason(_ error: Error) -> String {
        switch error {
        case let reason as DeliveryFailure: return reason.rawValue
        case Refusal.expired: return "retired"
        case Refusal.redirect: return "redirect"
        case Refusal.invalid: return "invalid"
        case PinnedHTTPClient.Failure.timedOut: return "timeout"
        case PinnedHTTPClient.Failure.connectionFailed: return "connection"
        case PinnedHTTPClient.Failure.malformedResponse: return "response"
        case PinnedHTTPClient.Failure.responseTooLarge: return "limit"
        case is NextVideoReadPolicy.Deferred: return "until-play"
        default: return "transport"
        }
    }
    private static let maximumURLBytes = PinnedHTTPClient.Limits().maximumHeaderBytes

    // Share the four upstream slots across mounts and preparation. A new seek may
    // replace a pending opening or an older seek of its own file. Never queue
    // speculative work or evict another player's active stream.
    private struct Transfer: Sendable {
        let id: UUID
        let playback: ObjectIdentifier?
        let work: Task<Void, Error>
        var replacing: Bool
    }
    private static let active = OSAllocatedUnfairLock(initialState: [Transfer]())

    private static func withConnection(playback: ObjectIdentifier?,
                                       _ read: @escaping @Sendable () async throws -> Void) async throws {
        try Task.checkCancellation()
        let id = UUID()
        let work = try active.withLock { transfers in
            var retiring: Task<Void, Error>?
            if transfers.count >= 4 {
                guard let playback,
                      let victim = transfers.firstIndex(where: { !$0.replacing && $0.playback == nil }) ??
                        transfers.firstIndex(where: { !$0.replacing && $0.playback == playback }) else { throw Refusal.expired }
                retiring = transfers.remove(at: victim).work
            }
            let task = Task { [retiring] in
                if let retiring {
                    retiring.cancel()
                    _ = await retiring.result
                    // Don't chain up more replacements behind a stalled cancellation.
                    active.withLock { slots in
                        if let index = slots.firstIndex(where: { $0.id == id }) { slots[index].replacing = false }
                    }
                }
                try Task.checkCancellation()
                try await read()
            }
            transfers.append(Transfer(id: id, playback: playback, work: task, replacing: retiring != nil))
            return task
        }
        defer { active.withLock { $0.removeAll { $0.id == id } } }
        try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    static func inWindow(position: Double, duration: Double) -> Bool {
        NextEpisodePreparationBudget.inVideoWindow(position: position, duration: duration)
    }

    private struct File: Equatable, Sendable {
        let length: Int
        let validator: String?
        let mediaType: String

        // Range replies can alternate between a specific type and octet-stream.
        // The file identity for joins and renewal remains the validator plus length.
        static func == (lhs: File, rhs: File) -> Bool {
            lhs.length == rhs.length && lhs.validator == rhs.validator
        }

        // Use a strong entity tag, or a modification time sufficiently older
        // than the server's Date to account for clock skew (RFC 9110, 8.8.2.2).
        private static func condition(_ headers: [String: String]) -> String? {
            if let tag = headers["etag"] {
                guard tag.utf8.count <= 512, tag.count > 2, tag.first == "\"", tag.last == "\"",
                      tag.dropFirst().dropLast().utf8.allSatisfy({ $0 == 33 || (35...126).contains($0) })
                else { return nil }
                return tag
            }
            guard let modified = headers["last-modified"], let date = headers["date"],
                  modified.utf8.count == 29, date.utf8.count == 29 else { return nil }
            let parser = DateFormatter()
            parser.locale = Locale(identifier: "en_US_POSIX")
            parser.timeZone = TimeZone(secondsFromGMT: 0)
            parser.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
            guard let start = parser.date(from: modified), let served = parser.date(from: date),
                  parser.string(from: start) == modified, parser.string(from: served) == date,
                  served.timeIntervalSince(start) >= 60 else { return nil }
            return modified
        }

        // Content-Type is single-valued. The pinned client joins repeated
        // fields with a comma, which is valid only inside a quoted parameter.
        private static func singleMediaType(_ value: String) -> Bool {
            var quoted = false, escaped = false
            for character in value {
                if escaped { escaped = false }
                else if quoted && character == "\\" { escaped = true }
                else if character == "\"" { quoted.toggle() }
                else if character == "," && !quoted { return false }
            }
            return !quoted
        }

        init(_ head: Head, requested: Range<Int>, expectedSize: Int64?) throws {
            let headers = head.headers
            guard head.statusCode == 206 else { throw DeliveryFailure.status }
            guard let media = headers["content-type"], Self.singleMediaType(media) else { throw DeliveryFailure.mediaType }
            let type = media.lowercased()
                .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first?
                .trimmingCharacters(in: .whitespaces)
            guard let type, type == "application/octet-stream" || type == "application/x-matroska" ||
                    (type.hasPrefix("video/") && PinnedHTTPClient.isHTTPToken(String(type.dropFirst(6))))
            else { throw DeliveryFailure.mediaType }
            guard headers["transfer-encoding"] == nil,
                  (headers["content-encoding"] ?? "identity").lowercased() == "identity",
                  let field = headers["content-range"], let slash = field.lastIndex(of: "/"),
                  let size = Int(field[field.index(after: slash)...]), size > requested.lowerBound
            else { throw DeliveryFailure.range }
            guard expectedSize == nil || expectedSize == Int64(size) else { throw DeliveryFailure.size }
            let end = min(size, requested.upperBound)
            guard field == "bytes \(requested.lowerBound)-\(end - 1)/\(size)",
                  headers["content-length"] == String(end - requested.lowerBound) else { throw DeliveryFailure.range }
            length = size
            mediaType = type
            validator = Self.condition(headers)
            // One complete response never needs to be joined to another.
            guard validator != nil || (requested.lowerBound == 0 && end == size) else { throw DeliveryFailure.validator }
        }
    }

    private let delivery: URL
    private let expires: Date?
    private let file: File
    private let start: Data
    private let end: Data
    fileprivate let directMP4: Bool
    private static let ebmlHeader: [UInt8] = [0x1a, 0x45, 0xdf, 0xa3]
    fileprivate var hasEBMLHeader: Bool { start.starts(with: Self.ebmlHeader) }
    private let stream: Stream?
    private let available = OSAllocatedUnfairLock(initialState: true)
    var byteCount: Int { start.count + end.count }

    private init(source: URL, delivery: URL, file: File, start: Data, end: Data, stream: Stream?) {
        self.delivery = delivery
        self.expires = VideoDelivery.expiry(delivery)
        self.file = file
        self.start = start
        self.end = end
        self.directMP4 = source.pathExtension.lowercased() == "mp4"
            && (file.mediaType == "video/mp4" || file.mediaType == "application/octet-stream")
            && Self.hasMovieBoxes(start: start, end: end, length: file.length)
        self.stream = stream
    }

    // The local URL has no extension. Only advertise MP4 after checking a movie brand,
    // index and media in the bytes we already hold. Jump over payloads by box size,
    // never fetch extra headers and let the original URL handle anything ambiguous.
    private static func hasMovieBoxes(start: Data, end: Data, length: Int) -> Bool {
        var offset = 0, movie = false, media = false
        for _ in 0..<64 {
            let data: Data
            let index: Int
            if offset < start.count {
                data = start
                index = offset
            } else {
                data = end
                index = offset - (length - end.count)
            }
            guard index >= 0, index <= data.count - 8 else { return false }
            let box = String(decoding: data[(index + 4)..<(index + 8)], as: UTF8.self)
            var size = data[index..<(index + 4)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            if size == 1 {
                guard index <= data.count - 16 else { return false }
                size = data[(index + 8)..<(index + 16)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                guard size > 16 else { return false }
            }
            guard size >= 8, size <= UInt64(length - offset) else { return false }
            if offset == 0 {
                guard box == "ftyp", size >= 16, size % 4 == 0, start.count >= 16 else { return false }
                let brand = String(decoding: start[8..<12], as: UTF8.self)
                guard ["isom", "mp41", "mp42", "iso2", "iso3", "iso4", "iso5", "iso6", "avc1", "M4V "].contains(brand)
                else { return false }
            } else if box == "moov" {
                guard !movie, size > 16 else { return false }
                movie = true
            } else if box == "mdat" {
                media = size > 8
            } else if box == "moof" || box == "ftyp" || box == "pssh" {
                return false
            }
            offset += Int(size)
            if offset == length { return movie && media }
        }
        return false
    }

    fileprivate func deliveryLifetime(from start: Date) -> TimeInterval? {
        file.length > byteCount ? expires?.timeIntervalSince(start) : nil
    }

    fileprivate func canRenew(from source: URL) -> Bool { source != delivery }

    fileprivate func sameOpening(as previous: NextVideoBuffer) -> Bool {
        file == previous.file && start == previous.start && end == previous.end
    }

    private static func request(_ url: URL, _ range: Range<Int>, file: File?) -> PinnedHTTPClient.Request {
        var fields = ["Range": "bytes=\(range.lowerBound)-\(range.upperBound - 1)",
                      "User-Agent": PlayerMediaRequestIdentity.defaultUserAgent, "Accept-Encoding": "identity"]
        if let condition = file?.validator { fields["If-Range"] = condition }
        return .init(url: url, headers: fields)
    }

    // An exact episode match grants a playback choice. The separate six-minute
    // reader must not call an add-on action to resolve that choice. Check the
    // original URL and every redirect before opening a connection.
    private static let actions: Set<String> = [
        "resolve", "resolver", "play", "playback", "redirect", "proxy", "stream",
        "unrestrict", "magnet", "torrent", "debrid", "download", "transcode",
        "usenet", "nzb", "easynews", "realdebrid", "real-debrid", "alldebrid", "all-debrid", "premiumize", "torbox"
    ]

    fileprivate static func permitsReadAhead(_ url: URL) -> Bool {
        func isHash(_ text: some StringProtocol) -> Bool {
            (text.utf8.count == 40 || text.utf8.count == 64) && text.allSatisfy(\.isHexDigit)
        }
        guard url.absoluteString.utf8.count <= maximumURLBytes, url.port == nil || url.port == 443,
              ["mkv", "mp4", "m4v", "mov", "webm"].contains(url.pathExtension.lowercased()),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let path = parts.percentEncodedPath.removingPercentEncoding, !path.contains("%"),
              !path.contains("\\"), !path.contains("?"), !path.contains("#"),
              !path.lowercased().split(separator: "/").dropLast().contains(where: {
                  actions.contains(String($0)) || $0 == "." || $0 == ".." || $0.contains(":")
                      || isHash($0)
              }) else { return false }
        for field in parts.queryItems ?? [] {
            let key = field.name.lowercased()
            guard !actions.contains(key), !["action", "url", "target", "redirect_uri", "destination", "uri"].contains(key),
                  !key.contains("%"), field.value?.contains("://") != true,
                  field.value.map(isHash) != true else { return false }
        }
        guard let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")),
              !host.isEmpty, host != "localhost", !host.hasSuffix(".localhost"), !host.hasSuffix(".local")
        else { return false }
        return url.scheme?.lowercased() == "https" && url.user == nil && url.password == nil &&
            url.fragment == nil &&
            JSProviderURLPolicy.default.isAllowed(url)
    }

    // The same representation must supply the opening, index and every later
    // seek. A 200 fallback to If-Range would splice two different releases.
    private actor Part {
        var file: File?
        var data = Data()
        var remaining = 0

        func accept(_ head: Head, range: Range<Int>, expectedSize: Int64?, expected: File?) throws {
            if expected == nil, [301, 302, 303, 307, 308].contains(head.statusCode),
               let location = head.headers["location"] { throw Refusal.redirect(location) }
            let parsed = try File(head, requested: range, expectedSize: expectedSize)
            guard file == nil, expected == nil || expected == parsed else { throw DeliveryFailure.changed }
            file = parsed
            remaining = min(parsed.length, range.upperBound) - range.lowerBound
        }

        func accept(_ bytes: Data, sink: Sink?) async throws {
            guard file != nil, bytes.count <= remaining else { throw DeliveryFailure.body }
            remaining -= bytes.count
            if let sink { try await sink(bytes) }
            else { data.append(bytes) }
        }

        func finish() throws -> (File, Data) {
            guard let file, remaining == 0 else { throw DeliveryFailure.body }
            return (file, data)
        }
    }

    private static func read(_ url: URL, range: Range<Int>, expectedSize: Int64?, expected: File?,
                             stream: Stream?, current: @escaping Current, sink: Sink? = nil,
                             owner: NextVideoBuffer? = nil) async throws -> (File, Data) {
        guard !Task.isCancelled, await current() else { throw Refusal.expired }
        let part = Part()
        let request = request(url, range, file: expected)
        let receiveHead: @Sendable (Head) async throws -> Void = { head in
            guard !Task.isCancelled, await current() else { throw Refusal.expired }
            do {
                try await part.accept(head, range: range, expectedSize: expectedSize, expected: expected)
            } catch {
                // Once the delivery no longer matches, its old index and opening must not
                // survive as cache hits. A timeout or busy server alone proves no change.
                if expected != nil, (200...399).contains(head.statusCode) || [401, 403, 404, 410, 416].contains(head.statusCode) {
                    owner?.available.withLock { $0 = false }
                }
                throw error
            }
        }
        let receiveBody: Sink = { bytes in
            guard !Task.isCancelled, await current() else { throw Refusal.expired }
            try await part.accept(bytes, sink: sink)
        }
        try await withConnection(playback: sink == nil ? nil : owner.map(ObjectIdentifier.init)) {
            guard !Task.isCancelled, await current() else { throw Refusal.expired }
            if let stream {
                try await stream(request, receiveHead, receiveBody)
            } else {
                var limits = PinnedHTTPClient.Limits()
                // A resolver may have started a transfer even if its reply was lost.
                limits.retryAfterSend = expected != nil
                if expected == nil { limits.idleTimeout = limits.timeout }
                limits.maximumStreamBytes = range.count
                try await PinnedHTTPClient.stream(request, limits: limits, current: current,
                                                  onHead: receiveHead, onBody: receiveBody)
            }
            try Task.checkCancellation()
        }
        guard !Task.isCancelled, await current() else { throw Refusal.expired }
        return try await part.finish()
    }

    static func load(source: URL, expectedSize: Int64?, headBytes: Int = 8 << 20, tailBytes: Int = 1 << 20,
                     stream: Stream? = nil, permitsMediaLocation: NextVideoLocationCheck,
                     current: @escaping Current) async throws -> NextVideoBuffer {
        let expectedSize = expectedSize.flatMap { $0 > 0 ? $0 : nil }
        guard (16...(8 << 20)).contains(headBytes), (1...(1 << 20)).contains(tailBytes) else { throw Refusal.invalid }
        var seen = Set<URL>(), url = source
        while true {
            // Classify a contradictory member before an ordinary transport rejection
            // could send the same origin to the unbuffered player.
            guard url.absoluteString.utf8.count <= maximumURLBytes else { throw Refusal.invalid }
            guard try permitsMediaLocation(url) else { throw NextVideoReadPolicy.Conflict.unknown }
            guard seen.count <= 3, permitsReadAhead(url), seen.insert(url).inserted else { throw DeliveryFailure.destination }
            let file: File, start: Data
            do {
                (file, start) = try await read(url, range: 0..<headBytes, expectedSize: expectedSize,
                                               expected: nil, stream: stream, current: current)
            } catch Refusal.redirect(let location) {
                // A comma may be signed into a URL. A folded field separator
                // must never be percent-encoded into a different destination.
                guard location.utf8.count <= maximumURLBytes,
                      !location.contains(", "), !location.contains(",\t"),
                      let next = URL(string: location, relativeTo: url)?.absoluteURL else { throw Refusal.invalid }
                url = next
                continue
            }
            // Never hand a playlist, an add-on error page or a JSON reply to a
            // demuxer on the loopback origin.
            guard start.count >= 12, start.starts(with: ebmlHeader) ||
                  (file.mediaType != "application/x-matroska" && start[4..<8].elementsEqual("ftyp".utf8))
            else { throw DeliveryFailure.container }
            let tailOffset = max(start.count, file.length - tailBytes)
            var end = Data()
            if tailOffset < file.length {
                end = try await read(url, range: tailOffset..<file.length, expectedSize: expectedSize,
                                     expected: file, stream: stream, current: current).1
            }
            return NextVideoBuffer(source: source, delivery: url, file: file, start: start, end: end, stream: stream)
        }
    }

    /// A long pause with an otherwise valid URL needs only an identity check.
    /// This never extends the declared lifetime of a signed URL.
    fileprivate func revalidate(current: @escaping Current) async throws {
        guard file.length > byteCount else { return }
        let check = try await Self.read(delivery, range: 0..<16, expectedSize: Int64(file.length),
                                        expected: file, stream: stream, current: current, owner: self).1
        guard check.elementsEqual(start.prefix(16)) else {
            available.withLock { $0 = false }
            throw Refusal.invalid
        }
    }

    func mount(on gateway: CommunityStreamGateway, current: @escaping Current) throws -> URL {
        guard available.withLock({ $0 }) else { throw Refusal.invalid }
        let route = CommunityStreamGateway.BufferedFile { [self] live in
            { [self] request, head, body in
                try await serve(method: request.method, field: request.headers["Range"],
                                current: { [self] in await current() && live() && available.withLock { $0 } },
                                head: head, body: body)
            }
        }
        return try gateway.registerBufferedFile(upstream: delivery, file: route)
    }

    private func bounds(_ field: String?) throws -> Range<Int> {
        guard let field else { return 0..<file.length }
        let parts = field.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard field.hasPrefix("bytes="), parts.count == 2 else { throw Refusal.invalid }
        if parts[0].isEmpty {
            guard let count = Int(parts[1]), count > 0 else { throw Refusal.invalid }
            return max(0, file.length - count)..<file.length
        }
        guard let first = Int(parts[0]), first >= 0, first < file.length else { throw Refusal.invalid }
        if parts[1].isEmpty { return first..<file.length }
        guard let last = Int(parts[1]), last >= first else { throw Refusal.invalid }
        return first..<(min(last, file.length - 1) + 1)
    }

    private func serve(method: String, field: String?, current: @escaping Current,
                       head: @Sendable (Head) async throws -> Void, body: @escaping Sink) async throws {
        guard !Task.isCancelled, await current() else { throw Refusal.expired }
        let range: Range<Int>
        do { range = try bounds(field) }
        catch {
            try await head(.init(statusCode: 416, headers: [
                "content-range": "bytes */\(file.length)", "content-length": "0"
            ]))
            return
        }
        var headers = ["content-type": directMP4 ? "video/mp4" : "application/octet-stream", "content-length": String(range.count),
                       "accept-ranges": "bytes", "cache-control": "no-store"]
        if field != nil { headers["content-range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(file.length)" }
        try await head(.init(statusCode: field == nil ? 200 : 206, headers: headers))
        if method == "HEAD" { return }
        let tailOffset = file.length - end.count
        let prefix = range.clamped(to: 0..<start.count)
        if !prefix.isEmpty { try await send(start[prefix], current: current, to: body) }
        let missing = range.clamped(to: start.count..<tailOffset)
        if !missing.isEmpty {
            _ = try await Self.read(delivery, range: missing, expectedSize: Int64(file.length), expected: file,
                                    stream: stream, current: current, sink: body, owner: self)
        }
        let suffix = range.clamped(to: tailOffset..<file.length)
        if !suffix.isEmpty {
            try await send(end[(suffix.lowerBound - tailOffset)..<(suffix.upperBound - tailOffset)], current: current, to: body)
        }
    }

    private func send(_ data: Data, current: Current, to body: Sink) async throws {
        var rest = data
        while !rest.isEmpty {
            guard !Task.isCancelled, await current() else { throw Refusal.expired }
            let chunk = rest.prefix(128 * 1024)
            try await body(chunk)
            rest = rest.dropFirst(chunk.count)
        }
    }
}

/// Owned by a single mounted player. Selecting a candidate (usually at 40%)
/// never opens it. Only healthy playback of its predecessor may do that.
@MainActor
final class NextVideoPreloader {
    struct Key: Equatable {
        let episode: String
        let generation: Int
        let source: URL
    }

    typealias Owner = @MainActor @Sendable () -> Bool
    typealias Prepare = @MainActor @Sendable (
        URL, Int64?, @escaping NextVideoLocationCheck, @escaping NextVideoBuffer.Current
    ) async throws -> NextVideoBuffer

    struct Ready {
        fileprivate let ticket = UUID()
        fileprivate let key: Key
        fileprivate let issued: Date
        fileprivate var checked: Date
        fileprivate let video: NextVideoBuffer
        fileprivate let current: Owner
        fileprivate let renewed: Bool

        // An uncached read or initial seek still needs the signed URL after the switch.
        // A fully buffered file has no delivery deadline.
        private let margin = PreparedEpisodeAttemptPolicy.initialReadMargin

        fileprivate func canContinue(at now: Date) -> Bool {
            video.deliveryLifetime(from: now).map { $0 > margin } ?? true
        }

        /// Renew once, allowing for the countdown and the initial uncached reads.
        fileprivate func renewWithin(at now: Date, remaining: TimeInterval) -> TimeInterval? {
            guard !renewed, video.canRenew(from: key.source),
                  let lifetime = video.deliveryLifetime(from: issued), lifetime > margin,
                  let left = video.deliveryLifetime(from: now), left <= remaining + PreparedEpisodeAttemptPolicy.handoffMargin else { return nil }
            return min(90, max(5, lifetime - PreparedEpisodeAttemptPolicy.handoffMargin))
        }
    }

    private let maxAge: TimeInterval
    private let now: () -> Date
    private let prepare: Prepare
    private var task: Task<Void, Never>?
    private var attempt: Key?
    private var holdGeneration: Int?
    private var reportedHolds = Set<String>()

    private func hold(_ key: Key, _ reason: String) {
        if holdGeneration != key.generation {
            holdGeneration = key.generation
            reportedHolds.removeAll()
        }
        guard reportedHolds.insert(reason).inserted else { return }
        DiagnosticsLog.log("binge", "next video deferred reason=\(reason)")
    }
    private var ready: Ready?
    private var handoff: (key: Key, ticket: UUID)?
    private var opening: NextVideoInput?
    private var active: URL?
    private var deadline: (source: URL, expires: Date?)?
    private struct Conflict {
        let key: Key
        let current: Owner
        let sources: Set<URL>
        var replacement: Key?
    }
    private var conflict: Conflict?
    private var playbackConflict: Conflict?
    var busy: Bool { task != nil }

    // At most one signed date parse per selection, even on a four-Hz playback clock.
    func sourceExpiry(_ source: URL) -> Date? {
        if deadline?.source != source { deadline = (source, VideoDelivery.expiry(source)) }
        return deadline?.expires
    }

    /// After a pause the origin can expire while a complete file or the pinned delivery
    /// remains usable. Both players check the exact opening before replacing the selection.
    func needsSignedRenewal(_ key: Key, preparedAt: Date?, position: Double, duration: Double) -> Bool {
        let clock = now()
        guard conflict?.key != key, PreparedEpisodeAttemptPolicy.needsSignedRenewal(
            preparedAt: preparedAt, now: clock, position: position, duration: duration,
            sourceExpiry: sourceExpiry(key.source)) else { return false }
        guard let ready, ready.key == key, fresh(ready) else { return true }
        guard let lifetime = ready.video.deliveryLifetime(from: clock) else { return false }
        return lifetime <= duration - position + PreparedEpisodeAttemptPolicy.handoffMargin
    }

    func conflictingSource(episode: String, generation: Int) -> URL? {
        guard let conflict, conflict.key.episode == episode, conflict.key.generation == generation,
              conflict.current() else { return nil }
        return conflict.key.source
    }

    /// Reserve one already verified alternate for the next eligible tick. This
    /// never starts a lookup or a read, and cannot reopen the refused member.
    func allowReplacement(for key: Key, with source: URL) -> Bool {
        guard !Task.isCancelled, attempt == key, let denied = conflict, denied.key == key,
              denied.current(), denied.sources.count == 1, denied.replacement == nil,
              !denied.sources.contains(source), NextVideoBuffer.permitsReadAhead(source) else { return false }
        conflict?.replacement = Key(episode: key.episode, generation: key.generation, source: source)
        return true
    }

    /// Transfer the refusal before take retires the preparation. A replacement
    /// decoder or audio retry can retire many preparations for this same episode.
    func beginAdvance(episode: String, generation: Int) -> Set<URL> {
        guard !Task.isCancelled else { return [] }
        if conflictingSource(episode: episode, generation: generation) != nil {
            playbackConflict = conflict
        } else if playbackConflict?.key.episode != episode {
            clearRejectedSource()
        }
        return rejectedSources(episode: episode)
    }

    func rejectedSources(episode: String?) -> Set<URL> {
        guard !Task.isCancelled, let playbackConflict, playbackConflict.key.episode == episode else { return [] }
        guard playbackConflict.current() else { clearRejectedSource(); return [] }
        return playbackConflict.sources
    }

    func clearRejectedSource() { playbackConflict = nil }

    func canUseSource(_ key: Key) -> Bool {
        if let conflict, conflict.key.episode == key.episode, conflict.key.generation == key.generation,
           conflict.sources.contains(key.source) { return false }
        guard !rejectedSources(episode: key.episode).contains(key.source) else { return false }
        guard let expires = sourceExpiry(key.source), expires <= now() else { return true }
        return ready.map { $0.key == key && fresh($0) } ?? false
    }

    init(maxAge: TimeInterval = 600, now: @escaping () -> Date = Date.init, prepare: @escaping Prepare = { source, size, permits, current in
        try await CommunityStreamGateway.shared.start()
        return try await PinnedHTTPClient.withTimeout(30) {
            try await NextVideoBuffer.load(source: source, expectedSize: size, permitsMediaLocation: permits, current: current)
        }
    }) {
        self.maxAge = maxAge
        self.now = now
        self.prepare = prepare
    }

    func update(_ key: Key, position: Double, duration: Double, eligible: Bool, expectedSize: Int64?,
                permitsMediaLocation: @escaping NextVideoLocationCheck,
                onConflict: @escaping @MainActor @Sendable () -> Void = {},
                authorized: @escaping Owner = { true }, allow: () -> Bool, current: @escaping Owner) {
        if let handoff {
            if handoff.key == key {
                if !current() || !authorized() { self.handoff = nil }
                return
            }
            self.handoff = nil
        }
        if let conflict, conflict.key.episode == key.episode, conflict.key.generation == key.generation {
            guard conflict.current(), conflict.replacement == key else { return }
            if attempt == conflict.key { attempt = nil }
        }
        if attempt != nil && attempt != key { invalidate() }
        guard attempt == nil || (authorized() && current()) else {
            task?.cancel()
            task = nil
            ready = nil
            // Keep the attempt identity. Re-enabling the option must not send
            // a second account-backed request for this generation.
            return
        }
        guard NextVideoBuffer.inWindow(position: position, duration: duration) else { return }
        guard eligible else {
            if attempt == nil { hold(key, "playback") }
            return
        }
        let permitted: Owner = { current() && authorized() }
        if let ready, task == nil {
            let checked = now()
            let age = checked.timeIntervalSince(ready.checked)
            guard age >= 0, ready.current() else { invalidate(); return }
            let remaining = duration - position
            if let window = ready.renewWithin(at: checked, remaining: remaining) {
                guard remaining <= window, permitted(), allow() else { return }
                self.ready = nil
                begin(key, position: position, duration: duration, expectedSize: expectedSize,
                      permitsMediaLocation: permitsMediaLocation, onConflict: onConflict,
                      permitted: permitted, current: current, previous: ready.video)
                return
            }
            guard age >= maxAge - 120, ready.canContinue(at: checked) else { return }
            guard allow() else { invalidate(); return }
            task = Task(priority: .utility) { [weak self] in
                defer { if !Task.isCancelled { self?.task = nil } }
                do {
                    try await PinnedHTTPClient.withTimeout(10) {
                        try await ready.video.revalidate { await permitted() }
                    }
                    guard !Task.isCancelled, let self, self.attempt == key, permitted() else { return }
                    self.ready?.checked = checked
                } catch {
                    if !Task.isCancelled { self?.ready = nil }
                }
            }
            return
        }
        guard attempt == nil else { return }
        guard current() else { hold(key, "ownership"); return }
        guard authorized() else { hold(key, "policy"); return }
        if let expires = sourceExpiry(key.source),
           expires.timeIntervalSince(now()) <= duration - position + PreparedEpisodeAttemptPolicy.handoffMargin {
            hold(key, "expiry")
            return
        }
        guard NextVideoBuffer.permitsReadAhead(key.source) else {
            attempt = key
            hold(key, "until-play")
            return
        }
        guard allow() else { hold(key, "selection"); return }
        attempt = key
        DiagnosticsLog.log("binge", "next video loading remainingSeconds=\(Int(duration - position))")
        begin(key, position: position, duration: duration, expectedSize: expectedSize,
              permitsMediaLocation: permitsMediaLocation, onConflict: onConflict,
              permitted: permitted, current: current, previous: nil)
    }

    private func begin(_ key: Key, position: Double, duration: Double, expectedSize: Int64?,
                       permitsMediaLocation: @escaping NextVideoLocationCheck,
                       onConflict: @escaping @MainActor @Sendable () -> Void,
                       permitted: @escaping Owner, current: @escaping Owner, previous: NextVideoBuffer?) {
        let started = now()
        task = Task(priority: .utility) { [weak self, prepare] in
            defer { if !Task.isCancelled { self?.task = nil } }
            do {
                let admitted = !Task.isCancelled && permitted()
                guard admitted else { return }
                #if canImport(VortxEngine)
                if SourceDecisions.warmingEnabled {
                    // Both player shells have excluded live and same-episode requests before begin.
                    let retry = previous != nil
                    let proceed = await Task.detached(priority: .utility) {
                        SourceDecisions.warm(position: position, duration: duration, retry: retry, current: admitted)
                    }.value
                    guard proceed, !Task.isCancelled, permitted() else { return }
                }
                #endif
                let video = try await prepare(key.source, expectedSize, permitsMediaLocation, { await permitted() })
                if let previous {
                    let same = await Task.detached(priority: .utility) { video.sameOpening(as: previous) }.value
                    guard same else { throw URLError(.cannotDecodeContentData) }
                }
                guard !Task.isCancelled, let self, self.attempt == key, permitted() else { return }
                self.ready = Ready(key: key, issued: started, checked: started, video: video, current: current,
                                   renewed: previous != nil)
                DiagnosticsLog.log("binge", "next video ready bytes=\(video.byteCount)")
            } catch let reason as NextVideoReadPolicy.Conflict {
                guard !Task.isCancelled, let self, self.attempt == key, permitted() else { return }
                self.ready = nil
                let refused = (self.conflict?.sources ?? []).union([key.source])
                self.conflict = Conflict(key: key, current: current, sources: refused)
                onConflict()
                DiagnosticsLog.log("binge", "next video rejected conflicting episode reason=\(reason.rawValue)")
            } catch {
                if !Task.isCancelled {
                    DiagnosticsLog.log("binge", "next video unavailable, keeping normal playback reason=\(NextVideoBuffer.failureReason(error))")
                }
            }
        }
    }

    private func fresh(_ ready: Ready) -> Bool {
        let clock = now()
        let age = clock.timeIntervalSince(ready.checked)
        return age >= 0 && age < maxAge && ready.canContinue(at: clock) && ready.current()
    }

    func take(_ key: Key?) -> Ready? {
        let candidate = ready
        invalidate()
        guard let candidate, key == candidate.key, fresh(candidate) else { return nil }
        handoff = (candidate.key, candidate.ticket)
        return candidate
    }

    /// Stop only unfinished reads. Keep a completed buffer or a claimed handoff and
    /// never reopen a spent request merely because the network changed back.
    func pauseSpeculation() {
        task?.cancel()
        task = nil
    }

    func invalidate() {
        conflict = nil
        deadline = nil
        handoff = nil
        pauseSpeculation()
        ready = nil
        attempt = nil
    }

    func open(_ ready: Ready?, episode: String, source: URL) -> URL? {
        // A copied value or another preloader must not open the prepared transport twice.
        guard let ready, ready.ticket == handoff?.ticket, episode == ready.key.episode,
              source == ready.key.source else { return nil }
        handoff = nil
        guard fresh(ready) else { return nil }
        discardOpening()
        let current = ready.current
        guard let url = try? ready.video.mount(on: .shared, current: { await current() }) else { return nil }
        opening = NextVideoInput(source: source, url: url, directMP4: ready.video.directMP4,
                                 hasEBMLHeader: ready.video.hasEBMLHeader, current: { [weak self] in
            guard let self, opening?.url == url || active == url else { return false }
            return current()
        }) { [weak self] candidate in
            guard let self else { return false }
            return opening === candidate && fresh(ready)
        }
        return url
    }

    func openingInput(matching transport: URL?) -> NextVideoInput? {
        guard let opening, opening.url == transport else { return nil }
        return opening
    }

    func discardOpening() {
        if let opening { CommunityStreamGateway.shared.retireBufferedFile(opening.url) }
        opening = nil
    }

    /// Release the old mount only after the new player command has succeeded.
    func didLoad(_ url: URL?) {
        if let active, active != url { CommunityStreamGateway.shared.retireBufferedFile(active) }
        if let opening, opening.url != url { CommunityStreamGateway.shared.retireBufferedFile(opening.url) }
        if let opening, opening.url == url { DiagnosticsLog.log("binge", "next video mounted") }
        active = opening?.url == url ? url : (active == url ? active : nil)
        opening = nil
    }

    func stop() {
        clearRejectedSource()
        invalidate()
        didLoad(nil)
    }

    deinit {
        task?.cancel()
        if let active { CommunityStreamGateway.shared.retireBufferedFile(active) }
        if let opening { CommunityStreamGateway.shared.retireBufferedFile(opening.url) }
    }
}
#endif

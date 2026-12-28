import Foundation

enum LiveRecordingFailure: Error {
    case unavailable, restricted, changed, full, missing, conflict
}

/// These locators live only for the selected session. The provider is the exact installed
/// station owner. The viewer then approves one specific public media host and source.
struct LiveRecordingSource: Identifiable, Equatable, Sendable, CustomStringConvertible {
    let url: URL
    let ordinal: Int
    var id: Int { ordinal }
    var description: String { "LiveRecordingSource" }

    private static func publicAddress(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(),
              host.range(of: #"^[a-z0-9.-]+\.[a-z]{2,}\z"#, options: .regularExpression) != nil,
              ![".lan", ".localdomain", ".home.arpa"].contains(where: host.hasSuffix) else { return false }
        let address = host + url.path.lowercased()
        return !["debrid", "torbox", "premiumize", "torrent", "usenet", "nzb", "/resolve/", "/redirect/",
                 "/proxy/", "/download/", "/unrestrict/", "/command/", "/files/"].contains(where: address.contains)
    }

    static func endpoint(_ channel: LiveGuideChannel, resource: String) -> URL? {
        guard channel.isLinearStation, resource == "stream" || resource == "meta",
              let base = URL(string: channel.addonBase), base.scheme == "https", base.port == nil,
              publicAddress(base), ReceiverURLPolicy.permits(base), base.path == "/manifest.json", base.query == nil,
              base.absoluteString == channel.addonBase, channel.addonBase.hasSuffix("/manifest.json"),
              channel.id.range(of: #"^[A-Za-z0-9][A-Za-z0-9:._-]{0,95}\z"#, options: .regularExpression) != nil,
              !["magnet", "cmd", "command", "file", "download", "torrent", "nzb", "debrid", "usenet"].contains(
                channel.id.prefix { $0 != ":" }.lowercased()),
              let meta = LiveGuidePolicy.metaURL(for: channel) else { return nil }
        if resource == "meta" { return meta }
        return URL(string: String(channel.addonBase.dropLast("manifest.json".count))
                   + "stream/\(channel.type)/\(channel.id).json")
    }

    static func mediaURL(_ raw: String) -> URL? {
        guard raw.utf8.count <= 512, let url = URL(string: raw), url.absoluteString == raw,
              AirPlayVideoPolicy.permits(url, headers: nil), url.port == nil,
              url.pathExtension.lowercased() == "m3u8", !raw.contains("%"),
              publicAddress(url), url.path.hasSuffix(".m3u8"), !url.path.contains("//") else { return nil }
        let slugs = url.deletingPathExtension().path.split(separator: "/").map(String.init)
        let reserved: Set<String> = ["token", "user", "pass", "password", "auth", "secret", "login", "key", "api"]
        guard (1...3).contains(slugs.count), slugs.allSatisfy({
            $0.range(of: #"^[A-Za-z0-9_-]{1,16}\z"#, options: .regularExpression) != nil && !reserved.contains($0.lowercased())
        }) else { return nil }
        let channelRoot = ["live", "hls", "tv", "channels"].contains(slugs[0])
        let index = ["index", "playlist", "media", "stream"].contains(slugs.last!)
        guard slugs.count == 1 || (slugs.count == 2 && (channelRoot || index)) || (channelRoot && index) else { return nil }
        return url
    }

    private static func permitsLabel(_ field: ThemeFileJSON.Value?) -> Bool {
        guard let field else { return true }
        guard case let .string(label) = field, label.utf8.count <= 1024,
              !label.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return false }
        let text = label.lowercased()
        let compact = text.filter(\.isLetter)
        return !["debrid", "torbox", "premiumize", "torrent", "usenet", "magnet", "widevine", "playready",
                 "fairplay", "encrypted", "protected", "norecord", "recordingprohibited", "unrestrict", "catchup"]
            .contains(where: compact.contains) &&
            !["[rd]", "[ad]", "[pm]", "[tb]", "rd+", "ad+", "pm+", "tb+", "://"].contains(where: text.contains) &&
            !text.split { !$0.isLetter && !$0.isNumber }.contains { ["drm", "p2p", "nzb", "vod", "cmd", "peer"].contains($0) }
    }

    /// Decode the original row rather than a projection that may have discarded rights,
    /// provider identifiers, request headers, external routes or protection hints.
    static func choices(_ data: Data) -> [Self] {
        guard let text = String(data: data, encoding: .utf8),
              case let .object(body) = ThemeFileJSON.read(text, maxDepth: 5),
              body.keys == ["streams"], case let .array(rows) = body["streams"], rows.count <= 128 else { return [] }
        func allowsRecording(_ fields: ThemeFileJSON.Object) -> Bool {
            ["recordable", "allowRecording"].allSatisfy { fields[$0].map { $0 == .bool(true) } ?? true }
        }
        var claims: [String: Int] = [:]
        let choices = rows.enumerated().compactMap { index, entry -> Self? in
            guard case let .object(row) = entry, case let .string(raw) = row["url"] else { return nil }
            claims[raw, default: 0] += 1
            guard Set(row.keys).isSubset(of: ["url", "name", "title", "description", "behaviorHints", "recordable", "allowRecording"]),
                  ["name", "title", "description"].allSatisfy({ permitsLabel(row[$0]) }),
                  allowsRecording(row), let url = mediaURL(raw) else { return nil }
            if let metadata = row["behaviorHints"] {
                guard case let .object(hints) = metadata,
                      Set(hints.keys).isSubset(of: ["notWebReady", "recordable", "allowRecording"]),
                      hints["notWebReady"].map({ $0 == .bool(false) }) ?? true, allowsRecording(hints) else { return nil }
            }
            return Self(url: url, ordinal: index + 1)
        }
        return choices.filter { claims[$0.url.absoluteString] == 1 }
    }
}

/// No master playlists, keys (even METHOD=NONE), maps, interstitials, gaps, discontinuities,
/// overlap rewrites or inferred numbering. Only adjacent files on the approved origin.
struct LiveRecordingPlaylist: Sendable {
    struct Segment: Equatable, Sendable {
        let sequence: Int
        let seconds: Double
        let url: URL
        let date: Date?
    }

    let target: Int
    let segments: [Segment]

    init(data: Data, base: URL) throws {
        let invalid = LiveRecordingFailure.restricted
        guard LiveRecordingSource.mediaURL(base.absoluteString) == base, data.count <= 256 * 1024,
              let text = String(data: data, encoding: .utf8) else { throw invalid }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n")
        guard text.hasPrefix("#EXTM3U"), lines.first == "#EXTM3U" else { throw invalid }
        var date: Date?, declared = false
        var duration: Double?, target: Int?, sequence: Int?, version: Int?
        var segments: [Segment] = [], seen = Set<URL>()
        let folder = base.deletingLastPathComponent()
        for line in lines.dropFirst() {
            guard line.utf8.count <= 1024, !line.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw invalid }
            let value = line.drop { $0 != ":" }.dropFirst()
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                guard sequence == nil, segments.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }), let n = Int(value), n >= 0, n < Int.max - 256 else { throw invalid }
                sequence = n
            } else if line.hasPrefix("#EXT-X-TARGETDURATION:") {
                guard target == nil, segments.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }), let n = Int(value), (1...30).contains(n) else { throw invalid }
                target = n
            } else if line.hasPrefix("#EXT-X-VERSION:") {
                guard version == nil, value.count == 1, let n = Int(value), (1...7).contains(n) else { throw invalid }
                version = n
            } else if line.hasPrefix("#EXTINF:") {
                guard duration == nil, let target, sequence != nil,
                      let comma = value.firstIndex(of: ","),
                      value[..<comma].utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }), let n = Double(value[..<comma]),
                      n.isFinite, n >= 0.5, n.rounded() <= Double(target) else { throw invalid }
                duration = n
            } else if line.hasPrefix("#EXT-X-PROGRAM-DATE-TIME:") {
                let parser = ISO8601DateFormatter()
                if value.contains(".") { parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds] }
                let stamp = String(value)
                guard !declared, stamp.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?(?:Z|[+-][0-9]{2}:?[0-9]{2})\z"#,
                                            options: .regularExpression) != nil,
                      let start = parser.date(from: stamp),
                      date.map({ abs(start.timeIntervalSince($0)) <= 0.025 }) ?? true else { throw invalid }
                date = start
                declared = true
            } else if line == "#EXT-X-INDEPENDENT-SEGMENTS" {
                continue
            } else {
                guard let seconds = duration, let sequence, segments.count < 128,
                      let url = URL(string: String(line), relativeTo: folder)?.absoluteURL,
                      [url.lastPathComponent, url.path, url.absoluteString].contains(String(line)),
                      url.deletingLastPathComponent() == folder, url.query == nil, url.fragment == nil,
                      url.lastPathComponent.range(of: #"^[A-Za-z0-9_-]{1,48}\.ts\z"#, options: .regularExpression) != nil,
                      seen.insert(url).inserted else { throw invalid }
                segments.append(.init(sequence: sequence + segments.count, seconds: seconds, url: url, date: date))
                date = date?.addingTimeInterval(seconds)
                declared = false
                duration = nil
            }
        }
        guard let target, !declared, duration == nil, !segments.isEmpty else { throw invalid }
        self.target = target
        self.segments = segments
    }

    func newSegments(after old: Self?) throws -> [Segment] {
        guard let old else { return Array(segments.suffix(1)) }
        guard let first = segments.first, let last = old.segments.last, target == old.target,
              first.sequence >= old.segments[0].sequence, first.sequence <= last.sequence + 1,
              segments.last!.sequence >= last.sequence else { throw LiveRecordingFailure.changed }
        if first.sequence == last.sequence + 1, let lastStart = last.date {
            guard let nextStart = first.date, abs(nextStart.timeIntervalSince(lastStart) - last.seconds) <= 0.025
            else { throw LiveRecordingFailure.changed }
        }
        let previous = Dictionary(uniqueKeysWithValues: old.segments.map { ($0.sequence, $0) })
        let urls = Set(old.segments.map(\.url))
        for segment in segments {
            if segment.sequence <= last.sequence {
                guard segment == previous[segment.sequence] else { throw LiveRecordingFailure.changed }
            } else if urls.contains(segment.url) { throw LiveRecordingFailure.changed }
        }
        return segments.filter { $0.sequence > last.sequence }
    }

    /// Demand a clear, single-program transport stream. Check every packet, including adaptation
    /// fields and the programme map. A sync byte alone or a .ts extension conveys no authority.
    static func clearTransportStream(_ data: Data) -> Bool {
        guard data.count >= 3 * 188, data.count <= 16 * 1024 * 1024, data.count.isMultiple(of: 188) else { return false }
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Bool in
            func field(_ i: Int, _ mask: UInt8) -> Int { Int(bytes[i] & mask) << 8 | Int(bytes[i + 1]) }
            func descriptors(_ index: Int, _ end: Int) -> Bool {
                var cursor = index
                while cursor < end {
                    guard cursor + 2 <= end, bytes[cursor] != 0x09 else { return false }
                    cursor += 2 + Int(bytes[cursor + 1])
                }
                return cursor == end
            }
            var pmt: Int?, video: Int?, hasVideo = false
            for packet in stride(from: 0, to: bytes.count, by: 188) {
                let end = packet + 188, flags = bytes[packet + 3]
                guard bytes[packet] == 0x47, bytes[packet + 1] & 0x80 == 0, flags & 0xc0 == 0,
                      flags & 0x30 != 0 else { return false }
                let pid = field(packet + 1, 0x1f)
                guard pid != 1 else { return false } // conditional access table
                var at = packet + 4
                if flags & 0x20 != 0 { at += 1 + Int(bytes[at]) }
                guard at <= end else { return false }
                if flags & 0x10 == 0 {
                    guard at == end else { return false }
                    continue
                }
                guard at < end else { return false }
                let starts = bytes[packet + 1] & 0x40 != 0
                if pid == 0 || pid == pmt || pid == 0x11 {
                    guard starts, bytes[at] == 0 else { return false }
                    at += 1
                    guard at + 12 <= end else { return false }
                    let stop = at + 3 + field(at + 1, 0x0f)
                    guard stop <= end, stop >= at + 12, bytes[at + 6] == 0, bytes[at + 7] == 0 else { return false }
                    var crc: UInt32 = .max
                    for index in at..<stop {
                        crc ^= UInt32(bytes[index]) << 24
                        for _ in 0..<8 { crc = (crc << 1) ^ ((crc >> 31 == 1) ? 0x04c11db7 : 0) }
                    }
                    guard crc == 0 else { return false }
                    if pid == 0x11 {
                        // The service description table is not a PES header. Reject a
                        // conditional-access service or descriptor before accepting the media.
                        guard bytes[at] == 0x42, stop >= at + 20 else { return false }
                        var cursor = at + 11
                        while cursor < stop - 4 {
                            guard cursor + 5 <= stop - 4, bytes[cursor + 3] & 0x10 == 0 else { return false }
                            let next = cursor + 5 + field(cursor + 3, 0x0f)
                            guard next <= stop - 4, descriptors(cursor + 5, next) else { return false }
                            cursor = next
                        }
                    } else if pid == 0 {
                        guard bytes[at] == 0, stop == at + 16, field(at + 8, 0xff) != 0 else { return false }
                        let map = field(at + 10, 0x1f)
                        guard map > 31, map < 8191, pmt == nil || pmt == map else { return false }
                        pmt = map
                    } else {
                        guard bytes[at] == 2, stop >= at + 21 else { return false }
                        var cursor = at + 12 + field(at + 10, 0x0f)
                        guard cursor <= stop - 4, descriptors(at + 12, cursor) else { return false }
                        var found: Int?
                        while cursor < stop - 4 {
                            guard cursor + 5 <= stop - 4 else { return false }
                            let next = cursor + 5 + field(cursor + 3, 0x0f)
                            guard next <= stop - 4, descriptors(cursor + 5, next) else { return false }
                            switch bytes[cursor] {
                            case 0x1b, 0x24:
                                guard found == nil else { return false }
                                found = field(cursor + 1, 0x1f)
                            case 0x0f, 0x11, 0x81, 0x87: break
                            default: return false
                            }
                            cursor = next
                        }
                        guard let found, found > 15, found < 8191, found != pmt, video == nil || video == found else { return false }
                        video = found
                    }
                } else if starts && pid != 8191 {
                    guard at + 9 <= end, bytes[at] == 0, bytes[at + 1] == 0, bytes[at + 2] == 1,
                          bytes[at + 6] & 0xf0 == 0x80 else { return false }
                    if pid == video, bytes[at + 3] & 0xf0 == 0xe0 { hasVideo = true }
                }
            }
            return hasVideo
        }
    }
}

#if !CINEMA_UI_SMOKE_RENDERER
/// Reuse the app's vetted HTTPS transport. It never follows redirects or shares a cookie jar.
struct LiveRecordingClient: Sendable {
    typealias Reader = @Sendable (PinnedHTTPClient.Request, PinnedHTTPClient.Limits) async throws -> PinnedHTTPClient.Response
    var station: String?
    var quota: (@Sendable (String, [String: String]) throws -> Bool)?
    private let read: Reader

    init(read: @escaping Reader = { try await PinnedHTTPClient.execute($0, limits: $1) }) {
        self.read = read
    }

    private func permitsConnection(_ headers: [String: String]) -> Bool {
        var maximum: UInt16?, used: UInt16 = 0
        for (key, raw) in headers {
            var name = key.lowercased().filter(\.isLetter)
            if name.first == "x" { name.removeFirst() }
            let active = ["activecons", "activeconnections", "activestreams"].contains(name)
            guard active || ["maxconnections", "maxstreams", "maxconcurrentstreams", "streamlimit",
                             "connectionlimit", "concurrentstreams"].contains(name) else { continue }
            guard raw.utf8.allSatisfy({ (48...57).contains($0) }), let value = UInt16(raw) else { return false }
            if active { used = max(used, value) }
            else { maximum = min(maximum ?? value, value) }
        }
        return maximum.map { used < $0 } ?? (used == 0)
    }

    private func fetch(_ url: URL, maximum: Int) async throws -> Data {
        try Task.checkCancellation()
        var limits = PinnedHTTPClient.Limits()
        limits.maximumBodyBytes = maximum
        limits.maximumWireBytes = maximum + 128 * 1024
        limits.timeout = 12
        limits.retryAfterSend = false
        let reply = try await read(.init(url: url), limits)
        try Task.checkCancellation()
        if let quota {
            guard let station, try quota(station, reply.headers) else { throw LiveRecordingFailure.conflict }
        }
        let mime = reply.headers["content-type"]?.lowercased().split(separator: ";").first?.trimmingCharacters(in: .whitespaces)
        let accepted: Set<String>
        switch url.pathExtension {
        case "m3u8": accepted = ["application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl", "audio/x-mpegurl"]
        case "ts": accepted = ["video/mp2t"]
        default: accepted = ["application/json"]
        }
        guard reply.statusCode == 200, reply.body.count <= maximum, !reply.body.isEmpty,
              let mime, accepted.contains(mime),
              permitsConnection(reply.headers),
              reply.headers["set-cookie"] == nil, reply.headers["location"] == nil,
              reply.headers["content-encoding"] == nil,
              LiveResponsePermissions.recording.allows(reply.headers)
        else { throw LiveRecordingFailure.restricted }
        return reply.body
    }

    func sources(_ channel: LiveGuideChannel) async throws -> [LiveRecordingSource] {
        guard let endpoint = LiveRecordingSource.endpoint(channel, resource: "stream") else { throw LiveRecordingFailure.restricted }
        return try await LiveRecordingSource.choices(fetch(endpoint, maximum: 256 * 1024))
    }

    func guide(_ channel: LiveGuideChannel) async throws -> LiveRecordingShow.Schedule {
        guard let endpoint = LiveRecordingSource.endpoint(channel, resource: "meta") else { throw LiveRecordingFailure.restricted }
        return try await LiveRecordingShow.schedule(fetch(endpoint, maximum: 2 * 1024 * 1024), channel: channel)
    }

    func playlist(_ source: LiveRecordingSource) async throws -> LiveRecordingPlaylist {
        guard LiveRecordingSource.mediaURL(source.url.absoluteString) == source.url else { throw LiveRecordingFailure.restricted }
        return try await LiveRecordingPlaylist(data: fetch(source.url, maximum: 256 * 1024), base: source.url)
    }

    func segment(_ segment: LiveRecordingPlaylist.Segment) async throws -> Data {
        let data = try await fetch(segment.url, maximum: 16 * 1024 * 1024)
        guard LiveRecordingPlaylist.clearTransportStream(data) else { throw LiveRecordingFailure.restricted }
        return data
    }
}
#endif

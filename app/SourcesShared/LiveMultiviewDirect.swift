import Foundation

/// A deliberately narrow native path. A channel catalogue alone is never a
/// playback grant. The bound installation must return one direct stream and
/// every subsequent playlist and transport segment must still be clear live HLS.
enum LiveMultiviewDirect {
    static let maximumDocument = 192 * 1024
    static let maximumSegment = 12 * 1024 * 1024

    struct Source: Sendable, CustomStringConvertible {
        let url: URL
        let budget: CoreMeta.LiveAllowance
        var limit: Int? { budget.remaining }
        var description: String { "Live source" }
    }
    struct Playlist: Sendable {
        let body: Data
        let live: Bool
        let children: Set<URL>
    }

    private static let limits: Set<String> = [
        "maxConnections", "max_connections", "maxStreams", "max_streams", "maxConcurrentStreams",
        "max_concurrent_streams", "connectionLimit", "streamLimit", "concurrentStreams"
    ]
    private static let active: Set<String> = [
        "active_cons", "activeConnections", "active_connections", "activeStreams", "active_streams"
    ]
    private static let accounts: Set<String> = ["userInfo", "user_info"]
    private static let counts = limits.union(active)
    private static let flags: Set<String> = ["live", "isLive", "direct", "drm", "isDrm", "encrypted", "protected"]
    private static let hints = counts.union(accounts).union(flags).union(["notWebReady"])
    private static let queryKeys: Set<String> = [
        "token", "sig", "signature", "expires", "expiry", "exp", "e", "auth", "auth_key", "hdnea", "hdnts",
        "policy", "key-pair-id", "hmac", "hash", "key", "session"
    ]

    static func supportsManifest(_ value: String) -> Bool {
        value.hasSuffix("/manifest.json") && checked(value).map { $0.query == nil } == true
    }

    /// Display fields can contradict an otherwise opaque URL. They never
    /// supply transport instructions, alternate sources or playback authority.
    static func supportsLabel(_ raw: String) -> Bool {
        guard raw.utf8.count <= 1024,
              !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return false }
        let value = raw.lowercased()
        let compact = value.filter(\.isLetter)
        guard !["debrid", "torbox", "premiumize", "torrent", "usenet", "magnet", "widevine", "playready",
                "fairplay", "encrypted", "unrestrict", "download", "timeshift", "catchup", "protected"]
            .contains(where: compact.contains),
              !["rd+", "ad+", "pm+", "tb+", "[rd]", "[ad]", "[pm]", "[tb]", "://"].contains(where: value.contains)
        else { return false }
        let words = value.split { !$0.isLetter && !$0.isNumber }
        return !words.contains { ["drm", "p2p", "nzb", "vod", "cmd", "command", "file", "peer", "peers"].contains($0) }
    }

    static func supportsID(_ value: String) -> Bool {
        guard !value.isEmpty, value != ".", value != "..", value.utf8.count <= 512,
              value.utf8.allSatisfy({ byte in
                  (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
                      || [43, 45, 46, 58, 95, 126].contains(byte)
              }) else { return false }
        let prefix = value.prefix { $0 != ":" }.lowercased()
        return !["magnet", "cmd", "command", "file", "download", "torrent", "nzb", "debrid", "usenet"].contains(prefix)
    }

    static func resource(manifest: String, type: String, id: String) -> URL? {
        guard ["tv", "channel", "channels", "live", "linear", "iptv"].contains(type.lowercased()),
              supportsManifest(manifest), supportsID(id) else { return nil }
        return URL(string: String(manifest.dropLast("manifest.json".count)) + "stream/\(type)/\(id).json")
    }

    /// Reject alternate transports and request instructions even on mixed rows that
    /// happen to contain a URL. The strict reader also rejects repeated JSON fields.
    static func source(body: Data, status: Int, headers: [String: String], type: String, id: String,
                       supplied: CoreMeta.LiveAllowance = .init(), onLimit: (Int) -> Void = { _ in }) -> Source? {
        guard status == 200, body.count <= maximumDocument,
              headers["content-type"]?.lowercased().split(separator: ";").first == "application/json",
              let text = String(data: body, encoding: .utf8),
              case let .object(root) = ThemeFileJSON.read(text, maxDepth: 5) else { return nil }
        var budget = supplied
        do {
            try collectHeaders(headers, budget: &budget)
            try collectCounts(root, budget: &budget)
        } catch {
            onLimit(0)
            return nil
        }
        if let cap = budget.remaining { onLimit(cap) }
        guard LiveResponsePermissions.multiview.allows(headers), case let .array(rows) = root["streams"], rows.count == 1,
              case let .object(row) = rows.first, case let .string(raw) = row["url"],
              let url = checked(raw), url.pathExtension.lowercased() == "m3u8" else { return nil }
        for (fields, permitted) in [
            (root, Set(["streams", "cacheMaxAge", "staleRevalidate", "staleError", "id", "type", "channelId", "behaviorHints"])),
            (row, Set(["url", "name", "title", "description", "id", "type", "channelId", "behaviorHints"]))
        ] {
            guard Set(fields.keys).isSubset(of: permitted.union(counts).union(accounts).union(flags)) else { return nil }
            for (key, expected) in [("id", id), ("channelId", id), ("type", type)] where fields.has(key) {
                guard case let .string(value) = fields[key], value.utf8.elementsEqual(expected.utf8) else { return nil }
            }
            for key in ["name", "title", "description"] where fields.has(key) {
                guard case let .string(label) = fields[key], supportsLabel(label) else { return nil }
            }
            for key in ["cacheMaxAge", "staleRevalidate", "staleError"] where fields.has(key) {
                guard case let .number(seconds) = fields[key], Int(exactly: seconds) != nil, seconds >= 0 else { return nil }
            }
            var locations = [fields]
            if let value = fields["behaviorHints"] {
                guard case let .object(nested) = value, Set(nested.keys).isSubset(of: hints) else { return nil }
                locations.append(nested)
            }
            for fields in locations {
                for key in accounts where fields.has(key) {
                    guard case let .object(user) = fields[key], Set(user.keys).isSubset(of: counts) else { return nil }
                    locations.append(user)
                }
            }
            for location in locations {
                for flag in flags where location.has(flag) {
                    guard location[flag] == .bool(["isLive", "live", "direct"].contains(flag)) else { return nil }
                }
                if let ready = location["notWebReady"], ready != .bool(false) { return nil }
            }
        }
        return Source(url: url, budget: budget)
    }

    /// Extract caps before validating an individual stream. Even an empty or
    /// unsupported result may carry a new zero allowance for other active panes.
    private static func collectCounts(_ fields: ThemeFileJSON.Object, budget: inout CoreMeta.LiveAllowance) throws {
        for key in fields.keys {
            if counts.contains(key) {
                let number: Int?
                switch fields[key] {
                case .number(let value): number = Int(exactly: value)
                case .string(let value): number = decimal(value)
                default: number = nil
                }
                guard let number, number >= 0 else { throw URLError(.badServerResponse) }
                if active.contains(key) { budget.observe(active: number) }
                else { budget.restrict(to: number) }
            } else if accounts.contains(key) || ["behaviorHints", "rights", "permissions"].contains(key) {
                guard case let .object(child) = fields[key] else { throw URLError(.badServerResponse) }
                try collectCounts(child, budget: &budget)
            } else if key == "streams", case let .array(rows) = fields[key] {
                for case let .object(row) in rows { try collectCounts(row, budget: &budget) }
            }
        }
    }

    static func headerLimit(_ headers: [String: String], supplied: CoreMeta.LiveAllowance = .init()) throws -> Int? {
        var budget = supplied
        try collectHeaders(headers, budget: &budget)
        return budget.remaining
    }

    private static func collectHeaders(_ headers: [String: String], budget: inout CoreMeta.LiveAllowance) throws {
        for (name, raw) in headers {
            var field = name.lowercased().filter(\.isLetter)
            if field.hasPrefix("x") { field.removeFirst() }
            let used = ["activecons", "activeconnections", "activestreams"].contains(field)
            guard used || ["maxconnections", "maxstreams", "maxconcurrentstreams", "streamlimit",
                           "connectionlimit", "concurrentstreams"].contains(field) else { continue }
            // Repeated non-framing fields are comma-folded by the pinned client.
            for item in raw.split(separator: ",", omittingEmptySubsequences: false) {
                guard let number = decimal(item.trimmingCharacters(in: .whitespaces)) else {
                    throw URLError(.badServerResponse)
                }
                if used { budget.observe(active: number) }
                else { budget.restrict(to: number) }
            }
        }
    }

    private static func decimal(_ raw: String) -> Int? {
        guard !raw.isEmpty, raw.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(raw)
    }

    /// The pinned transport also checks every numeric peer at connection time.
    /// Use only normal public DNS names and opaque signing parameters here.
    private static func checked(_ raw: String) -> URL? {
        guard raw.utf8.count <= 8192, raw.utf8.allSatisfy({ (33...126).contains($0) }),
              !raw.contains("\\"), let url = URL(string: raw), url.absoluteString == raw,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil, parts.fragment == nil,
              let host = parts.host?.lowercased(), host.contains("."), !host.hasSuffix(".local"),
              !host.hasSuffix(".internal"), !host.hasSuffix(".localhost"), !host.hasSuffix(".lan"),
              host.range(of: #"\A[a-z0-9.-]+\.[a-z]{2,}\z"#, options: .regularExpression) != nil,
              !parts.percentEncodedPath.contains("//"), !parts.percentEncodedPath.lowercased().contains("%2f"),
              let path = parts.percentEncodedPath.removingPercentEncoding,
              !path.contains(";"), (path.hasSuffix("/manifest.json") || !path.contains("=")),
              !path.contains("%"), !path.contains("\\"), !path.contains("?"), !path.contains("#"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let identity = host + "/" + path.lowercased()
        guard !["debrid", "torbox", "premiumize", "magnet:", "torrent", "usenet", "nzb", "/download/",
                "/cmd/", "/command/", "/resolve/", "/redirect/", "/proxy/", "/unrestrict/", "/files/",
                "/timeshift/", "/catchup/", "/vod/", "/movie/", "/series/"].contains(where: identity.contains)
        else { return nil }
        var seen: Set<String> = []
        for item in parts.queryItems ?? [] {
            let key = item.name.lowercased()
            guard queryKeys.contains(key), seen.insert(key).inserted, let value = item.value, !value.isEmpty,
                  !value.contains(":"), !value.contains("%"), !value.contains("\\"), !value.contains("//"),
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        }
        return url
    }

    /// Keep multiplexed variants and ordinary sliding MPEG-TS playlists. Rebuild
    /// references as root-relative paths so even a failed rewrite cannot expose a
    /// remote address to the player. No key, map, alternate URI or redirect tags.
    static func playlist(_ bytes: Data, at base: URL) -> Playlist? {
        guard bytes.count <= maximumDocument, let text = String(data: bytes, encoding: .utf8),
              let source = checked(base.absoluteString), source.pathExtension.lowercased() == "m3u8" else { return nil }
        let lines = text.split(whereSeparator: \.isNewline)
        guard lines.first == "#EXTM3U", lines.count <= 512 else { return nil }
        var result = ["#EXTM3U"]
        var target: Int?, sequence: Int?, expected: String?
        var variants = false, media = false
        var children = Set<URL>()
        for raw in lines.dropFirst() {
            let line = String(raw)
            guard line.utf8.count <= 8192, line == line.trimmingCharacters(in: .whitespaces),
                  !line.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            if !line.hasPrefix("#") {
                guard let suffix = expected, children.count < 64, !line.hasPrefix("//"), !line.contains("\\"),
                      let absolute = URL(string: line, relativeTo: base)?.absoluteURL,
                      let child = checked(absolute.absoluteString), child.host?.lowercased() == source.host?.lowercased(),
                      child.port == source.port, child.pathExtension.lowercased() == suffix,
                      let parts = URLComponents(url: child, resolvingAgainstBaseURL: false),
                      !parts.percentEncodedPath.hasPrefix("//"), child != source,
                      children.insert(child).inserted else { return nil }
                result.append(parts.percentEncodedPath + (parts.percentEncodedQuery.map { "?" + $0 } ?? ""))
                expected = nil
                continue
            }
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let value = parts.count == 2 ? String(parts[1]) : ""
            switch parts[0] {
            case "#EXT-X-TARGETDURATION":
                guard target == nil, let duration = decimal(value), (1...120).contains(duration) else { return nil }
                target = duration
            case "#EXT-X-MEDIA-SEQUENCE":
                guard sequence == nil, let number = decimal(value) else { return nil }
                sequence = number
            case "#EXT-X-VERSION", "#EXT-X-DISCONTINUITY-SEQUENCE":
                guard decimal(value) != nil else { return nil }
            case "#EXT-X-DISCONTINUITY", "#EXT-X-INDEPENDENT-SEGMENTS":
                guard parts.count == 1 else { return nil }
            case "#EXT-X-PROGRAM-DATE-TIME":
                continue
            case "#EXTINF":
                let duration = value.prefix { $0 != "," }
                guard !variants, expected == nil, let seconds = Double(duration), (0...120).contains(seconds),
                      seconds > 0, duration.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) else { return nil }
                expected = "ts"
                media = true
                result.append("#EXTINF:" + duration + ",")
                continue
            case "#EXT-X-STREAM-INF":
                guard !media, expected == nil, !value.uppercased().contains("URI"),
                      value.range(of: #"(?:^|,)BANDWIDTH=[1-9][0-9]*(?:,|$)"#, options: .regularExpression) != nil,
                      value.range(of: #"\A[A-Za-z0-9.,=" -]+\z"#, options: .regularExpression) != nil else { return nil }
                expected = "m3u8"
                variants = true
            default: return nil
            }
            result.append(line)
        }
        guard !children.isEmpty, expected == nil,
              media ? (target != nil && sequence != nil) : (variants && target == nil && sequence == nil) else { return nil }
        return Playlist(body: Data((result.joined(separator: "\n") + "\n").utf8), live: media, children: children)
    }

    static func clearTransportStream(_ data: Data) -> Bool {
        guard data.count >= 3 * 188, data.count <= maximumSegment, data.count % 188 == 0 else { return false }
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for start in stride(from: 0, to: bytes.count, by: 188) {
                guard bytes[start] == 0x47, bytes[start + 1] & 0x80 == 0,
                      bytes[start + 3] & 0xc0 == 0, bytes[start + 3] & 0x30 != 0 else { return false }
            }
            return true
        }
    }
}

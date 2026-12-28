import Foundation

/// One warm-up round owns one stats endpoint. A loopback port can change on foreground resume.
struct TorrentWarmup: Sendable {
    static let feature = "torrentSession"
    private static let limit = 32 * 1024

    struct Status {
        let id: UUID
        var line: String
        private(set) var seekRevision: UInt64 = 0
        private(set) var readWindow: ReadWindow?
        private var generation: UInt64?
        private var retiredGeneration: UInt64?
        private var lastSeek: ContinuousClock.Instant?

        init(id: UUID, line: String, lastSeek: ContinuousClock.Instant? = nil) {
            self.id = id
            self.line = line
            self.lastSeek = lastSeek
        }

        mutating func sought(at time: ContinuousClock.Instant = .now) {
            lastSeek = time
            seekRevision &+= 1
            retiredGeneration = generation
            readWindow = nil
        }

        mutating func update(_ window: ReadWindow?, issuedAt revision: UInt64) {
            readWindow = nil
            // A request crossing a seek could already describe the new reader. Discard
            // the response, but do not retire that new generation on its next fresh poll.
            guard revision == seekRevision, let window else { return }
            guard window.generation != retiredGeneration, window.expires > .now else { return }
            if let lastSeek, window.observedAt < lastSeek { return }
            generation = window.generation
            readWindow = window
        }

        var displayLine: String { ReadWindow.display(line, readWindow) }
    }

    /// Reader demand describes one file range. Neither its offset nor its age is a playback clock.
    struct ReadWindow: Equatable, Sendable {
        let generation: UInt64
        let observedAt: ContinuousClock.Instant
        var expires: ContinuousClock.Instant { observedAt + .seconds(10) }
        let label: String

        static func display(_ summary: String, _ window: Self?) -> String {
            guard let window, window.expires > .now else { return summary }
            return summary + "\n" + window.label
        }

        static func decode(_ raw: Data?, size: UInt64, downloaded: UInt64,
                           requestedAt: ContinuousClock.Instant) -> Self? {
            guard let raw, let fields = try? OwnerHistoryExactJSON.Object(raw), fields.fields.count == 7 else { return nil }
            func number(_ name: String) -> UInt64? { TorrentWarmup.integer(fields[name]) }
            guard number("version") == 1,
                  let generation = number("generation"), (1...9_007_199_254_740_991).contains(generation),
                  let offset = number("offset"), offset < size,
                  let length = number("length"), length > 0, length <= min(8_388_608, size - offset),
                  let available = number("contiguous"), available <= min(length, downloaded),
                  let age = number("ageMs"), age < 10_000,
                  fields["missingCurrentPiece"] == Data((available == 0 ? "true" : "false").utf8) else { return nil }
            // Use request start as the conservative bound on when the reader was observed.
            let observedAt = requestedAt - .milliseconds(Int(age))
            guard observedAt + .seconds(10) > .now else { return nil }
            let detail = available == 0 ? "Waiting for a piece"
                : "\(TorrentWarmup.quantity(Double(available))) of \(TorrentWarmup.quantity(Double(length))) cached"
            return Self(generation: generation, observedAt: observedAt, label: "Current read · " + detail)
        }
    }

    struct Sample: Equatable {
        let summary: String
        let warm: Bool
        var needsTimedRetry = false
        var readWindow: ReadWindow?
        var line: String { ReadWindow.display(summary, readWindow) }
        static let waiting = Sample(summary: "Waiting for torrent data…", warm: false)
    }

    enum Outcome { case warm, retry, cold, retired }

    let request: URLRequest
    let selectedRequest: URLRequest?
    private let hash: String
    private let fileIdx: UInt32

    init?(playback: URL, base: String, isCustom: Bool) {
        guard let server = URLComponents(string: base), let host = server.host?.lowercased(), !host.isEmpty,
              let scheme = server.scheme?.lowercased(), ["http", "https"].contains(scheme),
              server.port.map({ (1...65535).contains($0) }) ?? true, server.query == nil, server.fragment == nil,
              let mounted = URLComponents(url: playback, resolvingAgainstBaseURL: false),
              mounted.scheme?.lowercased() == scheme, mounted.query == nil, mounted.fragment == nil else { return nil }
        // Only the embedded server rebinds. A custom server can itself be on localhost.
        if isCustom {
            guard mounted.host?.lowercased() == host, mounted.port == server.port,
                  mounted.user == server.user, mounted.password == server.password else { return nil }
        } else {
            let local = ["127.0.0.1", "localhost", "::1", "[::1]"]
            guard local.contains(host), local.contains(mounted.host?.lowercased() ?? ""),
                  server.port != nil, let port = mounted.port, (1...65535).contains(port),
                  server.user == nil, server.password == nil, mounted.user == nil, mounted.password == nil else { return nil }
        }
        let prefix = server.percentEncodedPath + "/"
        let path = mounted.percentEncodedPath
        guard path.hasPrefix(prefix) else { return nil }
        let parts = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let file = UInt32(parts[1]), String(file) == parts[1] else { return nil }
        let id = parts[0]
        guard id.utf8.count == 40, id.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        fileIdx = file
        hash = id.lowercased()
        let suffix = isCustom ? "" : "?view=transfer"
        guard let url = URL(string: "\(base)/\(id)/stats.json\(suffix)") else { return nil }
        request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        // Preserve port-move recovery, but never transfer evidence between two listeners.
        if !isCustom, mounted.host?.lowercased() == host, mounted.port == server.port,
           let selected = URL(string: "\(url.absoluteString)&fileIdx=\(file)") {
            selectedRequest = URLRequest(url: selected, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        } else {
            selectedRequest = nil
        }
    }

    /// File zero can be a movie fallback. Only the mounted source can attest to an explicit selection.
    func matchesSelection(infoHash: String?, index: Int?) -> Bool {
        selectedRequest != nil && infoHash?.lowercased() == hash && index == Int(fileIdx)
    }

    private static func fetch(_ request: URLRequest) async -> Data? {
        await StreamingServerConnectionPolicy.read(request, limit: limit)
    }

    /// Test ownership on both sides of every suspension, including a cancelled request returning nil.
    @MainActor
    func run(until deadline: Date = Date().addingTimeInterval(90),
             retryAfter: Date = Date().addingTimeInterval(24),
             selectedEnabled: () -> Bool = { false }, fromStart: () -> Bool = { true },
             seekRevision: () -> UInt64 = { 0 },
             publishWindow: (ReadWindow?, UInt64) -> Void = { _, _ in },
             current: () -> Bool, publish: (String) -> Void,
             read: (URLRequest) async -> Data? = fetch,
             pause: () async -> Void = { try? await Task.sleep(for: .seconds(2)) }) async -> Outcome {
        var aggregateNext = false
        while current(), !Task.isCancelled {
            guard Date() < deadline else { return .cold }
            let selected = !aggregateNext && selectedEnabled() ? selectedRequest : nil
            let revision = seekRevision()
            let requestedAt = ContinuousClock.now
            let data = await read(selected ?? request)
            guard current(), !Task.isCancelled else { return .retired }
            guard Date() < deadline else { return .cold }
            let observation = sample(data, selected: selected != nil && selectedEnabled(),
                                     fromStart: fromStart(), requestedAt: requestedAt)
            // A listener may have only torrent-wide counters. Keep the original poll budget.
            aggregateNext = selected != nil && observation == .waiting
            publish(observation.summary)
            publishWindow(observation.readWindow, revision)
            guard current(), !Task.isCancelled else { return .retired }
            if observation.warm { return .warm }
            // Stats cannot drive piece demand after the original reader stops. A valid
            // but incomplete sample can re-open the mount within the two-round limit.
            if observation.needsTimedRetry && Date() >= retryAfter { return .retry }
            await pause()
        }
        return .retired
    }

    private static func integer(_ token: Data?) -> UInt64? {
        guard let token, token.count <= 20, token.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return UInt64(String(decoding: token, as: UTF8.self))
    }

    func sample(_ data: Data?, selected: Bool = false, fromStart: Bool = true,
                requestedAt: ContinuousClock.Instant = .now) -> Sample {
        guard let data, data.count <= Self.limit, let object = try? OwnerHistoryExactJSON.Object(data),
              (try? object.text("infoHash").lowercased()) == hash else { return .waiting }
        func integer(_ name: String) -> UInt64? { Self.integer(object[name]) }
        var window: ReadWindow?
        let compact = object["transferVersion"] != nil
        let version = integer("transferVersion")
        var warm = false
        var transfer: [String] = []
        if version == 2 {
            guard selected, selectedRequest != nil, integer("fileIdx") == UInt64(fileIdx),
                  let size = integer("fileLength"), size > 0,
                  let bytes = integer("fileDownloaded"), bytes <= size,
                  let prefix = integer("contiguous"), prefix <= bytes, prefix <= 8_388_608,
                  let total = integer("downloaded"), bytes <= total else { return .waiting }
            let complete = bytes == size
            guard !complete || prefix == min(size, 8_388_608) else { return .waiting }
            warm = complete || (fromStart && prefix >= min(size, 3_000_001))
            transfer.append("\(Self.quantity(Double(bytes))) in selected file")
            transfer.append("\(Self.quantity(Double(prefix))) from start")
            window = ReadWindow.decode(object["readWindow"], size: size, downloaded: bytes, requestedAt: requestedAt)
        } else {
            guard compact ? version == 1 : object["connecting"] == nil else { return .waiting }
            if let bytes = integer("downloaded"), compact || bytes > 0 {
                transfer.append("\(Self.quantity(Double(bytes))) in torrent cache")
            }
        }

        // The older full response includes pending attempts in swarmConnections and may
        // substitute zero for a missing live sample. Only compact zeroes are authoritative.
        var counts: [String] = []
        if let peers = integer("peers"), compact || peers > 0 { counts.append("\(peers) connected") }
        if compact, let pending = integer("connecting") { counts.append("\(pending) connecting") }
        if let raw = object["downloadSpeed"], raw.count <= 48, let speed = Double(String(decoding: raw, as: UTF8.self)),
           speed.isFinite, speed >= 0, speed <= Double(UInt64.max), compact || speed > 0 {
            transfer.append("\(Self.quantity(speed))/s")
        }
        guard !counts.isEmpty || !transfer.isEmpty else { return .waiting }
        let title = (["Torrent"] + counts).joined(separator: " · ")
        let line = title + (transfer.isEmpty ? "" : "\n" + transfer.joined(separator: " · "))
        return Sample(summary: line, warm: warm, needsTimedRetry: !warm, readWindow: window)
    }

    private static func quantity(_ bytes: Double) -> String {
        if bytes > 0, bytes < 1 { return "<1 B" }
        var amount = bytes
        var unit = "B"
        for next in ["KiB", "MiB", "GiB", "TiB", "PiB", "EiB"] where amount >= 1024 {
            amount /= 1024
            unit = next
        }
        return String(format: amount.rounded() == amount ? "%.0f" : "%.1f", amount) + " " + unit
    }
}

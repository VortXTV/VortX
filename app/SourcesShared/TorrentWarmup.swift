import Foundation

/// One warm-up round owns one stats endpoint. A loopback port can change on foreground resume.
struct TorrentWarmup: Sendable {
    struct Status {
        let id: UUID
        let line: String
    }

    struct Sample: Equatable {
        let line: String
        let warm: Bool
        static let waiting = Sample(line: "Waiting for torrent data…", warm: false)
    }

    enum Outcome { case warm, cold, retired }

    let request: URLRequest
    private let hash: String

    init?(playback: URL, base: String, isCustom: Bool) {
        guard let server = URLComponents(string: base), let host = server.host?.lowercased(), !host.isEmpty,
              let scheme = server.scheme?.lowercased(), ["http", "https"].contains(scheme),
              server.port != 0, server.query == nil, server.fragment == nil,
              let mounted = URLComponents(url: playback, resolvingAgainstBaseURL: false),
              mounted.scheme?.lowercased() == scheme else { return nil }
        // Only the embedded server rebinds. A custom server can itself be on localhost.
        if isCustom {
            guard mounted.host?.lowercased() == host, mounted.port == server.port,
                  mounted.user == server.user, mounted.password == server.password else { return nil }
        } else {
            let local = ["127.0.0.1", "localhost", "::1", "[::1]"]
            guard local.contains(host), local.contains(mounted.host?.lowercased() ?? "") else { return nil }
        }
        let prefix = server.percentEncodedPath + "/"
        let path = mounted.percentEncodedPath
        guard path.hasPrefix(prefix) else { return nil }
        let id = path.dropFirst(prefix.count).prefix { $0 != "/" }
        guard id.utf8.count == 40, id.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        hash = id.lowercased()
        let suffix = isCustom ? "" : "?view=transfer"
        guard let url = URL(string: "\(base)/\(id)/stats.json\(suffix)") else { return nil }
        request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    static func accepts(_ response: URLResponse, for request: URLRequest) -> Bool {
        guard let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200 && http.url == request.url
    }

    private static func fetch(_ request: URLRequest) async -> Data? {
        guard let (data, response) = try? await session.data(for: request),
              accepts(response, for: request) else { return nil }
        return data
    }

    /// Test ownership on both sides of every suspension, including a cancelled request returning nil.
    @MainActor
    func run(until deadline: Date = Date().addingTimeInterval(90),
             current: () -> Bool, publish: (String) -> Void,
             read: (URLRequest) async -> Data? = fetch,
             pause: () async -> Void = { try? await Task.sleep(for: .seconds(2)) }) async -> Outcome {
        while current(), !Task.isCancelled {
            guard Date() < deadline else { return .cold }
            let data = await read(request)
            guard current(), !Task.isCancelled else { return .retired }
            let observation = sample(data)
            publish(observation.line)
            if observation.warm { return .warm }
            await pause()
        }
        return .retired
    }

    func sample(_ data: Data?) -> Sample {
        guard let data, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["infoHash"] as? String)?.lowercased() == hash else { return .waiting }
        func number(_ name: String) -> NSNumber? {
            guard let value = object[name] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  value.doubleValue.isFinite, value.doubleValue >= 0 else { return nil }
            return value
        }
        func integer(_ name: String) -> UInt64? { number(name).flatMap { UInt64($0.stringValue) } }
        let compact = object["transferVersion"] != nil
        guard compact ? integer("transferVersion") == 1 : object["connecting"] == nil else { return .waiting }

        // The older full response includes pending attempts in swarmConnections and may
        // substitute zero for a missing live sample. Only compact zeroes are authoritative.
        var counts: [String] = []
        if let peers = integer("peers"), compact || peers > 0 { counts.append("\(peers) connected") }
        if compact, let pending = integer("connecting") { counts.append("\(pending) connecting") }
        var transfer: [String] = []
        let bytes = integer("downloaded")
        if let bytes, compact || bytes > 0 { transfer.append("\(Self.quantity(Double(bytes))) available") }
        if let speed = number("downloadSpeed")?.doubleValue, speed <= Double(UInt64.max), compact || speed > 0 {
            transfer.append("\(Self.quantity(speed))/s")
        }
        guard !counts.isEmpty || !transfer.isEmpty else { return .waiting }
        // The available bytes span the whole torrent, never an estimate of playback buffer.
        let title = (["Torrent"] + counts).joined(separator: " · ")
        let line = title + (transfer.isEmpty ? "" : "\n" + transfer.joined(separator: " · "))
        return Sample(line: line, warm: (bytes ?? 0) > 3_000_000)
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

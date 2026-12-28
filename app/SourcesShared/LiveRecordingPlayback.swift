import Foundation
import Network

enum LiveRecordingSeek {
    case back, forward, live

    func target(first: Double, position: Double, end: Double) -> Double? {
        guard first.isFinite, position.isFinite, end.isFinite, first >= 0, first < end else { return nil }
        switch self {
        case .back: return max(first, min(position - 15, end))
        case .forward: return max(first, min(position + 15, end))
        case .live: return end
        }
    }
}

struct LiveRecordingRequest: Sendable {
    let resource: String
    private let head: Bool
    private let range: String?

    init?(header: String, mount: UUID, port: UInt16) {
        let lines = header.components(separatedBy: "\r\n")
        let prefix = "/\(mount.uuidString)/"
        guard let first = lines.first?.split(separator: " "), first.count == 3, first[2] == "HTTP/1.1",
              first[0] == "GET" || first[0] == "HEAD", first[1].hasPrefix(prefix) else { return nil }
        head = first[0] == "HEAD"
        resource = String(first[1].dropFirst(prefix.count))
        guard resource == "live.m3u8" || resource.range(of: #"^[0-9]{1,18}\.ts\z"#, options: .regularExpression) != nil else { return nil }
        var host: String?, range: String?
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch line[..<colon].lowercased() {
            case "host":
                guard host == nil else { return nil }
                host = value
            case "range":
                guard range == nil, value.hasPrefix("bytes=") else { return nil }
                range = value
            default: break
            }
        }
        guard host == "127.0.0.1:\(port)" else { return nil }
        self.range = range
    }

    func response(_ body: Data) -> Data? {
        guard !body.isEmpty else { return nil }
        var status = "200 OK", bounds = 0..<body.count, extra = ""
        if let range {
            let parts = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count == 2, let first = Int(parts[0]), first >= 0, first < body.count,
                  let last = parts[1].isEmpty ? body.count - 1 : Int(parts[1]), last >= first else { return nil }
            bounds = first..<(min(last, body.count - 1) + 1)
            extra = "Content-Range: bytes \(first)-\(bounds.upperBound - 1)/\(body.count)\r\n"
            status = "206 Partial Content"
        }
        let mime = resource == "live.m3u8" ? "application/vnd.apple.mpegurl" : "video/mp2t"
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(mime)\r\nContent-Length: \(bounds.count)\r\n" +
            "\(extra)Accept-Ranges: bytes\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        var response = Data(header.utf8)
        if !head { response.append(body[bounds]) }
        return response
    }
}

/// AVPlayer reads one locally generated HLS timeline. This listener has no upstream URL,
/// DNS, forwarding or arbitrary file access. Each request rechecks the owner and mount.
@MainActor
final class LiveRecordingPlayback {
    private let mount: UUID
    private let vault: LiveRecordingVault
    private let current: @MainActor () -> Bool
    private var listener: NWListener?
    private var port: UInt16?
    private var clients: [ObjectIdentifier: NWConnection] = [:]

    init(mount: UUID, vault: LiveRecordingVault, current: @escaping @MainActor () -> Bool) {
        self.mount = mount
        self.vault = vault
        self.current = current
    }

    func start() async throws -> URL {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let server = try NWListener(using: parameters)
        listener = server
        server.newConnectionHandler = { [weak self] connection in
            Task { @MainActor [weak self] in
                guard let self else { connection.cancel(); return }
                self.accept(connection)
            }
        }
        server.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                Task { @MainActor [weak self] in
                    if let port = self?.listener?.port?.rawValue, port > 0 { self?.port = port }
                }
            case .failed, .cancelled, .waiting: Task { @MainActor [weak self] in self?.stop() }
            default: break
            }
        }
        server.start(queue: .main)
        for _ in 0..<100 {
            try Task.checkCancellation()
            guard listener === server, current() else { throw LiveRecordingFailure.changed }
            if let port, let url = URL(string: "http://127.0.0.1:\(port)/\(mount.uuidString)/live.m3u8") {
                return url
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw LiveRecordingFailure.unavailable
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = nil
        for connection in clients.values { connection.cancel() }
        clients.removeAll()
    }

    private func accept(_ connection: NWConnection) {
        guard listener != nil, clients.count < 8, current(),
              case let .hostPort(.ipv4(address), _) = connection.endpoint, address == IPv4Address("127.0.0.1")
        else { connection.cancel(); return }
        clients[ObjectIdentifier(connection)] = connection
        connection.start(queue: .main)
        receive(connection, Data())
        Task { @MainActor [weak self, weak connection] in
            try? await Task.sleep(for: .seconds(10))
            if let connection { self?.close(connection) }
        }
    }

    private func close(_ connection: NWConnection) {
        clients[ObjectIdentifier(connection)] = nil
        connection.cancel()
    }

    private func receive(_ connection: NWConnection, _ received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in
            Task { @MainActor [weak self] in
                guard let self, let port = self.port, error == nil, self.current(),
                      let data, !data.isEmpty, received.count + data.count <= 16 * 1024 else {
                    self?.close(connection)
                    return
                }
                let buffer = received + data
                guard buffer.range(of: Data("\r\n\r\n".utf8)) != nil else {
                    if complete { self.close(connection) } else { self.receive(connection, buffer) }
                    return
                }
                guard let request = LiveRecordingRequest(header: String(decoding: buffer, as: UTF8.self),
                                                         mount: self.mount, port: port),
                      let bytes = try? await self.vault.response(request, mount: self.mount), self.current(),
                      self.clients[ObjectIdentifier(connection)] != nil else {
                    self.close(connection)
                    return
                }
                connection.send(content: bytes, completion: .contentProcessed { [weak self] _ in
                    Task { @MainActor [weak self] in self?.close(connection) }
                })
            }
        }
    }
}

private extension LiveRecordingVault {
    func response(_ request: LiveRecordingRequest, mount: UUID) throws -> Data? {
        try request.response(resource(request.resource, mount: mount))
    }
}

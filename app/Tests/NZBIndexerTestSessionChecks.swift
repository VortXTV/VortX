// The Test button's live transport (NZBIndexerTestSession) against a loopback server on 127.0.0.1: a redirect off
// the saved origin is reported and never followed (one on it is), a 401 or 403 keeps its body (both the key refusal
// and the blocked-page reading depend on it), answers are capped, the time budget holds against a stalled or
// trickling answer, a refused or non-TLS connection gets its own reason, and cancelling throws. Nothing leaves this
// machine. Run: bash scripts/test-nzb-indexer-client.sh
import Darwin
import Foundation

/// The refusal an indexer sends with HTTP 403 when it reads the key as wrong.
private let error100 = Data("<error code='100' description='Incorrect user credentials'/>".utf8)

@main @MainActor private enum NZBIndexerTestSessionChecks {
    static var failures = 0

    static func main() async throws {
        let server = try LoopbackServer()
        let origin = URL(string: "http://127.0.0.1:\(server.port)/api")!
        func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(server.port)\(path)")! }
        func fetch(_ path: String, timeout: TimeInterval = 5) async throws -> NZBIndexerConnectionTest.Reply {
            let session = NZBIndexerTestSession(origin: origin)
            defer { session.close() }
            return try await session.fetch(url(path), timeout: timeout)
        }

        let away = try await fetch("/redirect-away?t=caps")
        check(away == .failed(.redirected), "a redirect off the saved origin is reported (got \(away))")
        // The target names this same server as localhost, a different origin: following it would show up here.
        check(!server.paths.contains("/elsewhere"), "the redirect target is never asked")

        let here = try await fetch("/redirect-here")
        check(here == .http(status: 200, body: Data("ok".utf8)), "a redirect on the saved origin is followed (got \(here))")

        let refused = try await fetch("/refused-key")
        check(refused == .http(status: 403, body: error100), "a refusal sent with 403 keeps its body (got \(refused))")

        let cap = NZBIndexerClient.maxResponseBytes
        if case .http(200, let body) = try await fetch("/at-cap", timeout: 20) {
            check(body.count == cap, "an answer at the cap is read whole (got \(body.count) bytes)")
        } else {
            check(false, "an answer at the cap is read whole")
        }
        let over = try await fetch("/over-cap", timeout: 20)
        check(over == .failed(.tooLarge), "one byte over the cap is too large (got \(over))")

        let clock = ContinuousClock()
        var started = clock.now
        let stalled = try await fetch("/stall", timeout: 1)
        check(stalled == .failed(.timedOut) && started.duration(to: clock.now) < .seconds(4),
              "a stalled answer times out within the budget (got \(stalled) after \(started.duration(to: clock.now)))")

        // A byte every 100 ms never trips the session's idle timeout, so only the fetch's own deadline can end it.
        started = clock.now
        let trickle = try await fetch("/trickle", timeout: 0.6)
        check(trickle == .failed(.timedOut) && started.duration(to: clock.now) < .seconds(3),
              "a trickling answer still ends at the deadline (got \(trickle) after \(started.duration(to: clock.now)))")

        let closedPort = try LoopbackServer.closedPort()
        let session = NZBIndexerTestSession(origin: URL(string: "http://127.0.0.1:\(closedPort)/api")!)
        let unreachable = try await session.fetch(URL(string: "http://127.0.0.1:\(closedPort)/api")!, timeout: 5)
        session.close()
        check(unreachable == .failed(.unreachable), "a refused connection is unreachable (got \(unreachable))")

        let tlsOrigin = URL(string: "https://127.0.0.1:\(server.port)/api")!
        let tlsSession = NZBIndexerTestSession(origin: tlsOrigin)
        let insecure = try await tlsSession.fetch(tlsOrigin, timeout: 5)
        tlsSession.close()
        check(insecure == .failed(.insecure), "a server that does not speak TLS is insecure (got \(insecure))")

        // Closing the editor cancels the test: the fetch throws instead of reporting a network outcome.
        let cancelled = Task { @MainActor () -> NZBIndexerConnectionTest.Reply in try await fetch("/stall", timeout: 10) }
        try await Task.sleep(for: .milliseconds(300))
        cancelled.cancel()
        do { _ = try await cancelled.value; check(false, "a cancelled fetch throws") }
        catch is CancellationError { check(true, "a cancelled fetch throws") }
        catch { check(false, "a cancelled fetch throws (\(error))") }

        print(failures == 0 ? "All indexer transport checks passed" : "\(failures) indexer transport check(s) failed")
        if failures > 0 { exit(1) }
    }

    static func check(_ condition: Bool, _ label: String) {
        if condition { print("PASS  \(label)") } else { failures += 1; print("FAIL  \(label)") }
    }
}

/// A tiny HTTP/1.1 server on 127.0.0.1 with one fixed answer per path; each connection gets its own thread. A TLS
/// greeting is answered at once with plain HTTP, the way a server that does not speak TLS meets one.
private final class LoopbackServer: @unchecked Sendable {
    enum Failure: Error { case setup }
    let port: UInt16
    private let lock = NSLock()
    private var asked: [String] = []
    var paths: [String] { lock.lock(); defer { lock.unlock() }; return asked }

    init() throws {
        let listener = try Self.listen()
        port = listener.port
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(listener.socket, nil, nil)
                guard client >= 0 else { return }
                Thread.detachNewThread { [self] in serve(client) }
            }
        }
    }

    /// A port nothing listens on: bound, read, then closed again.
    static func closedPort() throws -> UInt16 {
        let listener = try listen()
        close(listener.socket)
        return listener.port
    }

    private static func listen() throws -> (socket: Int32, port: UInt16) {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socket, $0, length) == 0 && Darwin.listen(socket, 16) == 0 && getsockname(socket, $0, &length) == 0
            }
        }
        guard socket >= 0, bound else { throw Failure.setup }
        return (socket, UInt16(bigEndian: address.sin_port))
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var head = [UInt8]()
        var byte: UInt8 = 0
        while !head.ends(with: [13, 10, 13, 10]) {
            guard read(client, &byte, 1) == 1 else { return }
            if head.isEmpty && byte == 0x16 { return answerTLSGreeting(client) }
            head.append(byte)
        }
        let target = String(decoding: head, as: UTF8.self).split(separator: " ").dropFirst().first.map(String.init) ?? ""
        lock.lock(); asked.append(target); lock.unlock()
        let path = target.split(separator: "?").first.map(String.init) ?? target
        func answer(_ status: String, _ headers: [String] = [], body: Data = Data()) {
            let lines = ["HTTP/1.1 \(status)"] + headers + ["Content-Length: \(body.count)", "Connection: close"]
            send(client, lines.joined(separator: "\r\n") + "\r\n\r\n")
            send(client, body)
        }
        switch path {
        case "/redirect-away": answer("302 Found", ["Location: http://localhost:\(port)/elsewhere"])
        case "/redirect-here": answer("302 Found", ["Location: /ok"])
        case "/ok": answer("200 OK", body: Data("ok".utf8))
        case "/refused-key": answer("403 Forbidden", ["Content-Type: application/xml"], body: error100)
        case "/at-cap": answer("200 OK", body: Data(repeating: 0x20, count: NZBIndexerClient.maxResponseBytes))
        case "/over-cap": answer("200 OK", body: Data(repeating: 0x20, count: NZBIndexerClient.maxResponseBytes + 1))
        case "/stall":
            send(client, "HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\nshort")
            Thread.sleep(forTimeInterval: 12)
        case "/trickle":
            send(client, "HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\n")
            for _ in 0..<100 {
                guard send(client, "a") else { return }
                Thread.sleep(forTimeInterval: 0.1)
            }
        default: answer("404 Not Found")
        }
    }

    /// Reads the whole TLS record first (5-byte header with its length, then the body), as a plain HTTP server would
    /// before answering; closing with it unread would reset the connection and test nothing about TLS.
    private func answerTLSGreeting(_ client: Int32) {
        var header = [UInt8](repeating: 0, count: 4)
        guard read(client, &header, 4) == 4 else { return }
        var left = Int(header[2]) << 8 | Int(header[3])
        var buffer = [UInt8](repeating: 0, count: 4096)
        while left > 0 {
            let count = read(client, &buffer, min(left, buffer.count))
            guard count > 0 else { return }
            left -= count
        }
        send(client, "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        shutdown(client, SHUT_WR)
        while read(client, &buffer, buffer.count) > 0 {}
    }

    @discardableResult private func send(_ client: Int32, _ text: String) -> Bool { send(client, Data(text.utf8)) }

    @discardableResult private func send(_ client: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let sent = write(client, raw.baseAddress! + offset, raw.count - offset)
                guard sent > 0 else { return false }
                offset += sent
            }
            return true
        }
    }
}

private extension Array where Element == UInt8 {
    func ends(with suffix: [UInt8]) -> Bool { count >= suffix.count && Array(self[(count - suffix.count)...]) == suffix }
}

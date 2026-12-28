import Foundation

// Source-only controlled boundaries for the ACTUAL WatchPartyClientSession.
// No networking, account singleton, Keychain, profile manager, native player or
// replacement auth/HTTP types. Nothing here prints requests or wire payloads.
enum AsyncHarnessError: Error {
    case assertion(String)
    case unexpectedHTTPRoute
    case wrongReplyKind
    case missingHandle
    case socketClosed
    case cleanup
}

@MainActor
func asyncRequire(_ condition: @autoclosure () -> Bool, _ label: String) throws {
    if !condition() { throw AsyncHarnessError.assertion(label) }
}

@MainActor
func asyncEventually(_ label: String, _ predicate: @MainActor () -> Bool) async throws {
    // Scheduling bound, not an elapsed-time sleep. The root harness additionally
    // owns a process timeout; a deadlock must never turn into a success result.
    for _ in 0..<4_096 {
        if predicate() { return }
        await Task.yield()
    }
    throw AsyncHarnessError.assertion("bounded scheduling wait: " + label)
}

@MainActor
func asyncDrain(_ count: Int = 64) async {
    for _ in 0..<count { await Task.yield() }
}

@MainActor
final class AsyncHarnessJob<Value> {
    private(set) var result: Result<Value, Error>?
    private var task: Task<Void, Never>?

    init(_ operation: @MainActor @escaping () async throws -> Value) {
        task = Task { @MainActor [weak self] in
            do {
                let value = try await operation()
                self?.result = .success(value)
            } catch {
                self?.result = .failure(error)
            }
        }
    }

    func cancel() { task?.cancel() }

    func value(_ label: String) async throws -> Value {
        try await asyncEventually(label) { self.result != nil }
        guard let result else { throw AsyncHarnessError.missingHandle }
        return try result.get()
    }
}

enum SyntheticParty {
    static let room = String(repeating: "o", count: 32)
    static let member = "member_bbbbbbbbbbbbbbbbbbbbb"
    static let capability = "capability_cccccccccccccccccc"
    static let invite = String(repeating: "d", count: 32)
    static let hostHandle = String(repeating: "h", count: 32)
    static let replacement = String(repeating: "n", count: 32)
    static let roomEnd = Int64(Date().timeIntervalSince1970 * 1_000) + 86_390_000
    static let ticket = "ticket_eeeeeeeeeeeeeeeeeeeee"
    static let generation = "generation_fffffffffffffffff"
    static let reservation = "reservation_gggggggggggggggg"
    static let title = "synthetic_title_token"

    static func snapshot(_ sequence: Int64, expiry: Int64 = roomEnd) -> WatchPartyClientSession.Snapshot {
        .init(roomGeneration: generation, leaderTerm: 1, serverSequence: sequence,
              memberCount: 2, leaseRemainingMs: 30_000, expiresAtMs: expiry, nonce: nil)
    }
}

@MainActor
final class ControlledHTTP {
    enum Kind: Equatable { case create, resume, invite, join, ticket, renew }

    enum Reply {
        case created(Int64, expiry: Int64 = SyntheticParty.roomEnd)
        case resumed(Int64, handle: String = SyntheticParty.hostHandle, expiry: Int64 = SyntheticParty.roomEnd)
        case resumeFailure(Int)
        case inviteFailure(Int)
        case invitation(seconds: Int, code: String = SyntheticParty.replacement)
        case joined(Int64, role: String)
        case ticket
        case renewed(Int64)
        case renewalFailure(Int)

        var kind: Kind {
            switch self {
            case .created: return .create
            case .resumed, .resumeFailure: return .resume
            case .invitation, .inviteFailure: return .invite
            case .joined: return .join
            case .ticket: return .ticket
            case .renewed, .renewalFailure: return .renew
            }
        }

        func response() throws -> AuthenticatedHTTPResponse {
            struct Created: Encodable {
                let roomId = SyntheticParty.room
                let leaderId = SyntheticParty.member
                let capability = SyntheticParty.capability
                let inviteCode: String
                let hostHandle: String
                let snapshot: WatchPartyClientSession.Snapshot
            }
            struct Joined: Encodable {
                let roomId = SyntheticParty.room
                let id = SyntheticParty.member
                let capability = SyntheticParty.capability
                let role: String
                let incarnation = 1
                let snapshot: WatchPartyClientSession.Snapshot
            }
            struct Ticket: Encodable { let ticket = SyntheticParty.ticket }
            struct Renewed: Encodable {
                let expiresAtMs: Int64 = 999_999
                let snapshot: WatchPartyClientSession.Snapshot
            }
            let data: Data
            switch self {
            case .created(let sequence, let expiry):
                data = try JSONEncoder().encode(Created(inviteCode: SyntheticParty.invite, hostHandle: SyntheticParty.hostHandle,
                                                        snapshot: SyntheticParty.snapshot(sequence, expiry: expiry)))
            case .resumed(let sequence, let handle, let expiry):
                data = try JSONEncoder().encode(Created(inviteCode: SyntheticParty.replacement, hostHandle: handle,
                                                        snapshot: SyntheticParty.snapshot(sequence, expiry: expiry)))
            case .resumeFailure(let status), .inviteFailure(let status):
                return .init(data: Data(), statusCode: status)
            case .invitation(let seconds, let code):
                data = try JSONSerialization.data(withJSONObject: ["inviteCode": code, "expiresIn": seconds])
            case .joined(let sequence, let role):
                data = try JSONEncoder().encode(Joined(role: role, snapshot: SyntheticParty.snapshot(sequence)))
            case .ticket:
                data = try JSONEncoder().encode(Ticket())
            case .renewalFailure(let status): return .init(data: Data(), statusCode: status)
            case .renewed(let sequence):
                data = try JSONEncoder().encode(Renewed(snapshot: SyntheticParty.snapshot(sequence)))
            }
            return AuthenticatedHTTPResponse(data: data, statusCode: [.create, .resume, .join].contains(kind) ? 201 : 200)
        }
    }

    final class Request {
        let id: Int
        let kind: Kind
        var cancelled = false
        var returnedToCaller = false
        var retainAfterCancellation: Bool
        fileprivate var continuation: CheckedContinuation<AuthenticatedHTTPResponse, Error>?

        init(id: Int, kind: Kind, retain: Bool) {
            self.id = id; self.kind = kind; self.retainAfterCancellation = retain
        }
    }

    private(set) var requests: [Request] = []
    private(set) var leaveAttempts = 0
    var leaveConfirmed = true
    private(set) var availabilityRequests = 0
    let box = String(repeating: "b", count: 32)
    let reader = String(repeating: "r", count: 32)
    var handoffResponse: Data?
    private(set) var handoffReads = 0
    var availabilityStatus = 200
    static let requestedBuild = ProcessInfo.processInfo.environment["PARTY_TEST_APP_BUILD"] ?? "missing"
    var availabilityResponse = #"{"enabled":true,"build":\#(requestedBuild),"protocol":1}"#
    var onAvailability: (@MainActor () -> Void)?
    private var queued: [Reply] = []
    var retainNextRequestAfterCancellation = false
    private(set) var boundaryValid = true

    func enqueue(_ reply: Reply) { queued.append(reply) }

    func pending(_ kind: Kind) -> [Request] {
        requests.filter { $0.kind == kind && $0.continuation != nil }
    }

    func send(_ request: URLRequest, hosts: Set<String>, limit: Int) async throws -> AuthenticatedHTTPResponse {
        // Inspect only; do not retain/log a bearer-bearing request or URL.
        boundaryValid = boundaryValid && request.value(forHTTPHeaderField: "X-VortX-Party-Build") == Self.requestedBuild
        if request.url?.path == "/v1/watch-parties-beta2/availability" {
            availabilityRequests += 1
            boundaryValid = boundaryValid && request.url?.scheme == "https" &&
                request.url?.host.map { hosts == Set([$0]) } == true &&
                request.url?.query == nil && request.url?.fragment == nil &&
                request.httpMethod == "GET" && request.httpBody == nil &&
                request.value(forHTTPHeaderField: "Authorization") == nil &&
                request.value(forHTTPHeaderField: "Cookie") == nil && !request.httpShouldHandleCookies &&
                request.cachePolicy == .reloadIgnoringLocalCacheData &&
                request.value(forHTTPHeaderField: "Cache-Control")?.contains("no-store") == true &&
                (0.1...5.0).contains(request.timeoutInterval) && (1...1024).contains(limit)
            await Task.yield()
            onAvailability?()
            return AuthenticatedHTTPResponse(data: Data(availabilityResponse.utf8), statusCode: availabilityStatus)
        }
        boundaryValid = boundaryValid && request.url?.scheme == "https" &&
            request.url?.host == "api.vortx.tv" && request.url?.query == nil &&
            request.url?.fragment == nil && request.httpMethod == "POST" &&
            hosts == Set(["api.vortx.tv"]) && limit == AuthenticatedHTTPTransport.controlResponseLimit
        let path = request.url?.path ?? ""
        if path == "/v1/watch-parties-beta2/handoff" || path == "/v1/watch-parties-beta2/handoff/read" {
            let payload = try JSONDecoder().decode([String: String].self, from: request.httpBody ?? Data())
            boundaryValid = boundaryValid && request.value(forHTTPHeaderField: "Authorization") != nil
            if path.hasSuffix("/read") {
                handoffReads += 1
                boundaryValid = boundaryValid && payload == ["box": box, "read": reader]
                return .init(data: handoffResponse ?? Data(), statusCode: handoffResponse == nil ? 204 : 200)
            }
            boundaryValid = boundaryValid && payload.isEmpty
            return .init(data: try JSONSerialization.data(withJSONObject: ["box": box, "read": reader, "expiresIn": 120]),
                         statusCode: 200)
        }
        if path == "/v1/watch-parties-beta2/\(SyntheticParty.room)/leave" {
            leaveAttempts += 1
            let body = try JSONSerialization.data(withJSONObject: ["ok": true, "closed": leaveConfirmed])
            return AuthenticatedHTTPResponse(data: body, statusCode: 200)
        }
        let kind: Kind
        let payload = try JSONDecoder().decode([String: String].self, from: request.httpBody ?? Data())
        boundaryValid = boundaryValid && request.value(forHTTPHeaderField: "Authorization") != nil
        if path == "/v1/watch-parties-beta2" {
            kind = .create
            boundaryValid = boundaryValid && payload.isEmpty
        } else if path == "/v1/watch-parties-beta2/resume" {
            kind = .resume
            boundaryValid = boundaryValid && payload == ["hostHandle": SyntheticParty.hostHandle]
        } else if path == "/v1/watch-parties-beta2/\(SyntheticParty.room)/invite" {
            kind = .invite
            boundaryValid = boundaryValid && payload == ["memberId": SyntheticParty.member, "capability": SyntheticParty.capability]
        } else if path == "/v1/watch-parties-beta2/\(SyntheticParty.room)/join" {
            kind = .join
            boundaryValid = boundaryValid && payload.keys.count == 1 && payload["inviteCode"] != nil
        }
        else if path == "/v1/watch-parties-beta2/\(SyntheticParty.room)/ticket" { kind = .ticket }
        else if path == "/v1/watch-parties-beta2/\(SyntheticParty.room)/renew" { kind = .renew }
        else { throw AsyncHarnessError.unexpectedHTTPRoute }
        let entry = Request(id: requests.count + 1, kind: kind,
                            retain: retainNextRequestAfterCancellation)
        retainNextRequestAfterCancellation = false
        requests.append(entry)
        defer { entry.returnedToCaller = true }
        let cancellationID = entry.id
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                entry.continuation = continuation
                if Task.isCancelled { self.cancel(entry.id) }
                if entry.continuation != nil, let index = queued.firstIndex(where: { $0.kind == kind }) {
                    let reply = queued.remove(at: index)
                    do { try self.complete(entry.id, reply) }
                    catch { self.fail(entry.id, error) }
                }
            }
        }, onCancel: { [weak self] in
            Task { @MainActor in self?.cancel(cancellationID) }
        })
    }

    func complete(_ id: Int, _ reply: Reply) throws {
        guard let entry = requests.first(where: { $0.id == id }),
              let continuation = entry.continuation else { throw AsyncHarnessError.missingHandle }
        guard entry.kind == reply.kind else { throw AsyncHarnessError.wrongReplyKind }
        let response = try reply.response()
        entry.continuation = nil
        continuation.resume(returning: response)
    }

    private func cancel(_ id: Int) {
        guard let entry = requests.first(where: { $0.id == id }) else { return }
        entry.cancelled = true
        if !entry.retainAfterCancellation { fail(id, CancellationError()) }
    }

    private func fail(_ id: Int, _ error: Error) {
        guard let entry = requests.first(where: { $0.id == id }),
              let continuation = entry.continuation else { return }
        entry.continuation = nil
        continuation.resume(throwing: error)
    }

    func cleanup() {
        queued.removeAll()
        for entry in requests { fail(entry.id, AsyncHarnessError.cleanup) }
    }
}

@MainActor
final class ControlledScheduler {
    final class Sleep {
        let id: Int
        let nanoseconds: UInt64
        let started: Double
        var cancelled = false
        var retainAfterCancellation = false
        fileprivate var continuation: CheckedContinuation<Void, Error>?

        init(id: Int, nanoseconds: UInt64, started: Double) {
            self.id = id; self.nanoseconds = nanoseconds; self.started = started
        }
    }

    var now: Double = 1_000
    private(set) var sleeps: [Sleep] = []
    var pending: [Sleep] { sleeps.filter { $0.continuation != nil } }

    func sleep(_ nanoseconds: UInt64) async throws {
        let entry = Sleep(id: sleeps.count + 1, nanoseconds: nanoseconds, started: now)
        sleeps.append(entry)
        let cancellationID = entry.id
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                entry.continuation = continuation
                if Task.isCancelled { self.cancel(entry.id) }
            }
        }, onCancel: { [weak self] in
            Task { @MainActor in self?.cancel(cancellationID) }
        })
    }

    // An intentionally retained canceled operation returns normally, exercising
    // the caller's post-await generation/socket/cancellation fences.
    func complete(_ id: Int) throws {
        guard let entry = sleeps.first(where: { $0.id == id }),
              let continuation = entry.continuation else { throw AsyncHarnessError.missingHandle }
        entry.continuation = nil
        continuation.resume()
    }

    private func cancel(_ id: Int) {
        guard let entry = sleeps.first(where: { $0.id == id }) else { return }
        entry.cancelled = true
        if !entry.retainAfterCancellation { fail(entry, CancellationError()) }
    }

    private func fail(_ entry: Sleep, _ error: Error) {
        guard let continuation = entry.continuation else { return }
        entry.continuation = nil
        continuation.resume(throwing: error)
    }

    func cleanup() { for entry in sleeps { fail(entry, AsyncHarnessError.cleanup) } }
}

struct SyntheticServerFrame: Encodable {
    var kind: String? = nil
    var role: String? = nil
    var chatId: String? = nil
    var chatPhone: Bool? = nil
    var ok: Bool? = nil
    var type: String? = nil
    var memberCount: Int? = nil
    var nonce: String? = nil
    var roomGeneration: String? = SyntheticParty.generation
    var leaderTerm: Int64? = 1
    var serverSequence: Int64? = nil
    var leaseRemainingMs: Int64? = nil
    var reservationId: String? = nil
    var ciphertext: String? = nil

    static func connected(_ role: String, sequence: Int64) -> Self {
        Self(kind: "connected", role: role, serverSequence: sequence)
    }

    static func proof(_ nonce: String, sequence: Int64, lease: Int64 = 30_000) -> Self {
        Self(kind: "lease.proof", nonce: nonce, serverSequence: sequence, leaseRemainingMs: lease)
    }

    static func event(_ type: String, sequence: Int64) -> Self {
        Self(type: type, memberCount: 2, serverSequence: sequence)
    }

    static func reservation(sequence: Int64) -> Self {
        Self(kind: "reservation", ok: true, serverSequence: sequence, reservationId: SyntheticParty.reservation)
    }
}

@MainActor
final class ControlledSocket: WatchPartySessionSocket {
    struct SentFrame: Decodable {
        let kind: String
        let enabled: Bool?
        let pair: String?
        let phone: String?
        let remote: Bool?
        let ok: Bool?
        let seq: Int64?
        let nonce: String?
        let reservationId: String?
        let serverSequence: Int64?
        let ciphertext: String?
    }

    final class Receive {
        let id: Int
        var cancelled = false
        var retainAfterCancellation = false
        fileprivate var continuation: CheckedContinuation<URLSessionWebSocketTask.Message, Error>?
        init(id: Int) { self.id = id }
    }

    var failChatWrites = false
    private(set) var resumed = false
    private(set) var closeCount = 0
    private(set) var receiveCalls = 0
    private(set) var sent: [SentFrame] = []
    private(set) var receives: [Receive] = []
    private var queued: [URLSessionWebSocketTask.Message] = []
    private var closed = false
    var selectedProtocol: String? = "vortx-party-v1"
    var pending: [Receive] { receives.filter { $0.continuation != nil } }
    var challenges: [SentFrame] { sent.filter { $0.kind == "lease.challenge" } }
    var publishes: [SentFrame] { sent.filter { $0.kind == "publish" } }

    func resume() { resumed = true }
    func waitForProtocol(timeoutNanoseconds: UInt64) async -> String? { selectedProtocol }

    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        guard !closed else { throw AsyncHarnessError.socketClosed }
        let data: Data
        switch message {
        case .data(let bytes): data = bytes
        case .string(let value): data = Data(value.utf8)
        @unknown default: throw AsyncHarnessError.socketClosed
        }
        let frame = try JSONDecoder().decode(SentFrame.self, from: data)
        if frame.kind.hasPrefix("chat."), failChatWrites { throw AsyncHarnessError.socketClosed }
        sent.append(frame)
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        receiveCalls += 1
        guard !closed else { throw AsyncHarnessError.socketClosed }
        let entry = Receive(id: receives.count + 1)
        receives.append(entry)
        let cancellationID = entry.id
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                entry.continuation = continuation
                if Task.isCancelled { self.cancel(entry.id) }
                if entry.continuation != nil, !queued.isEmpty {
                    self.complete(entry, queued.removeFirst())
                }
            }
        }, onCancel: { [weak self] in
            Task { @MainActor in self?.cancel(cancellationID) }
        })
    }

    func deliver(_ frame: SyntheticServerFrame, to id: Int? = nil) throws {
        let message = URLSessionWebSocketTask.Message.data(try JSONEncoder().encode(frame))
        try deliverMessage(message, to: id)
    }

    // Backend-shaped error fixtures bypass SyntheticServerFrame and its encoder.
    func deliverRawJSON(_ json: String, to id: Int? = nil) throws {
        try deliverMessage(.string(json), to: id)
    }

    private func deliverMessage(_ message: URLSessionWebSocketTask.Message, to id: Int?) throws {
        if let id {
            guard let entry = receives.first(where: { $0.id == id }),
                  entry.continuation != nil else { throw AsyncHarnessError.missingHandle }
            complete(entry, message)
        } else if let entry = pending.first {
            complete(entry, message)
        } else {
            guard !closed else { throw AsyncHarnessError.socketClosed }
            queued.append(message)
        }
    }

    private func complete(_ entry: Receive, _ message: URLSessionWebSocketTask.Message) {
        let continuation = entry.continuation
        entry.continuation = nil
        continuation?.resume(returning: message)
    }

    private func cancel(_ id: Int) {
        guard let entry = receives.first(where: { $0.id == id }) else { return }
        entry.cancelled = true
        if !entry.retainAfterCancellation { fail(entry, CancellationError()) }
    }

    private func fail(_ entry: Receive, _ error: Error) {
        let continuation = entry.continuation
        entry.continuation = nil
        continuation?.resume(throwing: error)
    }

    func close() {
        closeCount += 1
        closed = true
        queued.removeAll()
        for entry in pending { cancel(entry.id) }
    }

    func cleanup() {
        queued.removeAll()
        for entry in receives { fail(entry, AsyncHarnessError.cleanup) }
    }
}

@MainActor
final class ControlledTransport {
    let http = ControlledHTTP()
    let scheduler = ControlledScheduler()
    private(set) var sockets: [ControlledSocket] = []
    private(set) var socketBoundaryValid = true

    var dependencies: WatchPartyClientSession.Dependencies {
        .init(http: { [self] in try await http.send($0, hosts: $1, limit: $2) },
              makeSocket: { [self] url, protocols in
                  socketBoundaryValid = socketBoundaryValid && url.scheme == "wss" &&
                      url.host == "api.vortx.tv" && url.query == nil && url.fragment == nil &&
                      url.path == "/v1/watch-parties-beta2/\(SyntheticParty.room)/connect" &&
                      protocols.count == 2 && protocols.first == "vortx-party-v1" &&
                      protocols.last == "vortx-ticket.\(SyntheticParty.ticket)"
                  let socket = ControlledSocket()
                  sockets.append(socket)
                  return socket
              },
              sleep: { [self] in try await scheduler.sleep($0) })
    }

    func cleanup() {
        http.cleanup()
        scheduler.cleanup()
        for socket in sockets { socket.cleanup() }
    }
}

import CryptoKit
import Foundation
import Security

/// One optional phone on an already authenticated, chat-enabled socket. The browser
/// receives only a wrapped chat key. It never receives the playback key or playhead.
@MainActor
final class WatchPartyPhone {
    enum Command: String {
        case play, pause, back10, forward10

        /// Inputs are relative to the host player. Preserve its end margin and never
        /// let a forward jump in the last seconds turn into a backwards seek.
        func position(current: Double, duration: Double, seekable: Bool) -> Double? {
            guard current.isFinite, duration.isFinite, duration > 0, current >= 0,
                  current < duration, current <= 86_400 else { return nil }
            switch self {
            case .play, .pause: return current
            case .back10: return seekable && current > 0 ? max(0, current - 10) : nil
            case .forward10:
                let limit = duration > 30 ? duration - 5 : max(0, duration - 1)
                let target = min(current + 10, limit, 86_400)
                return seekable && target > current ? target : nil
            }
        }
    }

    struct Access: Equatable {
        let ticket: UUID
        let host: Bool
    }

    enum State { case opening, code, confirming, approving, linked }

    @MainActor
    final class View: CustomStringConvertible {
        let ticket = UUID()
        let state: State
        let host: Bool
        let remote: Bool
        fileprivate(set) var url: URL?
        fileprivate(set) var code: String?
        nonisolated var description: String { "WatchPartyPhoneView(<private>)" }

        fileprivate init(_ state: State, host: Bool, remote: Bool, url: URL?, code: String?) {
            self.state = state
            self.host = host
            self.remote = remote
            self.url = url
            self.code = code
        }
    }

    struct Outbound: CustomStringConvertible {
        let data: Data
        fileprivate let id = UUID()
        fileprivate let cancellation: Bool
        var description: String { "WatchPartyPhoneFrame(<private>)" }
    }

    private let room: String
    private let generation: String
    private var chatKey: SymmetricKey?
    private let now: () -> Double
    private let access: () -> Access?
    private let perform: (Command) -> Bool
    private let send: (Outbound) -> Void
    private let show: (View?) -> Void
    private var pair: String?
    private var pairingKey: SymmetricKey?
    private var member: String?
    private var owner: Access?
    private var view: View?
    private var deadline = 0.0
    private var wallDeadline = Date.distantPast
    private var lastTime = 0.0
    private var sequence: Int64 = 0
    private var lastCommand: Double?
    private var writing: UUID?
    private var dispatched = false

    init?(roomID: String, roomGeneration: String, roomKey: Data, now: @escaping () -> Double,
          access: @escaping () -> Access?, perform: @escaping (Command) -> Bool,
          send: @escaping (Outbound) -> Void, show: @escaping (View?) -> Void) {
        guard roomKey.count == 32, Self.decode(roomID, lengths: 32...32) != nil,
              Self.decode(roomGeneration, lengths: 22...128) != nil else { return nil }
        room = roomID
        generation = roomGeneration
        chatKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: roomKey),
            salt: Data(roomGeneration.utf8), info: Data("vortx/watch-party/chat/key/v1".utf8), outputByteCount: 32)
        self.now = now
        self.access = access
        self.perform = perform
        self.send = send
        self.show = show
    }

    func start() {
        guard pair == nil, chatKey != nil, let current = access() else { return }
        let start = now()
        guard start.isFinite, start >= lastTime else { return }
        var random = Data(count: 50)
        defer { random.resetBytes(in: 0..<random.count) }
        guard random.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 50, $0.baseAddress!) }) == errSecSuccess
        else { return }
        let id = Self.encode(random.prefix(18))
        pair = id
        pairingKey = SymmetricKey(data: random.suffix(32))
        owner = current
        lastTime = start
        deadline = start + 120_000
        wallDeadline = Date().addingTimeInterval(120)
        display(.opening)
        emit(["kind": "chat.phone.open", "pair": id])
    }

    func approve(ticket: UUID, remote: Bool) {
        guard valid(), view?.state == .confirming, view?.ticket == ticket, let pair, let member,
              let code = view?.code, !remote || owner?.host == true,
              let pairingKey, let chatKey else { return }
        let aad = Data("vortx/watch-party/phone/open/v1\n\(generation)\n\(member)\n\(remote ? "1" : "0")".utf8)
        var raw = chatKey.withUnsafeBytes { Data($0) }
        defer { raw.resetBytes(in: 0..<raw.count) }
        guard let combined = try? AES.GCM.seal(raw, using: pairingKey, authenticating: aad).combined,
              combined.count == 60, valid() else { cancel(); return }
        display(.approving, remote: remote)
        emit(["kind": "chat.phone.approve", "pair": pair, "phone": member,
              "code": code, "remote": remote, "box": Self.encode(combined)])
    }

    func dismiss() { if view?.state != .linked { cancel() } }
    func update() { if pair != nil { _ = valid() } }
    func cancel() { clear(revoke: true) }
    func retire() { chatKey = nil; clear(revoke: false) }

    private func valid() -> Bool {
        guard pair != nil else { return false }
        let time = now()
        guard let owner, owner == access(), time.isFinite, time >= lastTime,
              view?.state == .linked || (time < deadline && Date() < wallDeadline) else {
            cancel()
            return false
        }
        lastTime = time
        return true
    }

    private func clear(revoke: Bool) {
        guard let old = pair else { return }
        pair = nil
        pairingKey = nil
        owner = nil
        member = nil
        deadline = 0
        wallDeadline = .distantPast
        sequence = 0
        lastCommand = nil
        writing = nil
        dispatched = false
        view?.code = nil
        view?.url = nil
        view = nil
        show(nil)
        if revoke { emit(["kind": "chat.phone.cancel", "pair": old], cancellation: true) }
    }

    private func display(_ state: State, remote: Bool = false, url: URL? = nil, code: String? = nil) {
        view?.url = nil
        view?.code = nil
        view = View(state, host: owner?.host == true, remote: remote, url: url, code: code)
        show(view)
    }

    private func emit(_ fields: [String: Any], cancellation: Bool = false) {
        guard let bytes = try? JSONSerialization.data(withJSONObject: fields) else { return }
        let frame = Outbound(data: bytes, cancellation: cancellation)
        if !cancellation { writing = frame.id; dispatched = false }
        send(frame)
    }

    /// Queued writes are still bound to their socket by the caller. Revocation must be
    /// allowed even after local consent is withdrawn. Every other grant is checked again.
    func maySend(_ frame: Outbound) -> Bool {
        if frame.cancellation { return true }
        guard frame.id == writing, !dispatched, valid() else { return false }
        dispatched = true
        return true
    }

    func sent(_ frame: Outbound) {
        if writing == frame.id { writing = nil }
    }

    func sendFailed(_ frame: Outbound) {
        if writing == frame.id { cancel() }
    }

    func receive(_ data: Data) {
        guard valid(), let pair, data.count <= 1_280,
              let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              fields["pair"] as? String == pair, let kind = fields["kind"] as? String,
              data.count(where: { $0 == 58 }) == fields.count else { return }
        switch kind {
        case "chat.phone.ticket":
            guard view?.state == .opening, dispatched, fields.count == 4,
                  Self.integer(fields["expiresIn"]) == 120, let ticket = fields["ticket"] as? String,
                  Self.decode(ticket, lengths: 32...32) != nil, let pairingKey else { return }
            let key = pairingKey.withUnsafeBytes { Self.encode(Data($0)) }
            var route = URLComponents()
            route.scheme = "https"
            route.host = "party.vortx.tv"
            route.path = "/chat"
            route.fragment = "v=1&room=\(room)&ticket=\(ticket)&key=\(key)"
            guard let url = route.url else { cancel(); return }
            writing = nil
            display(.code, url: url)
        case "chat.phone.pending":
            guard view?.state == .code, fields.count == 5,
                  let code = fields["code"] as? String, code.utf8.count == 6,
                  code.utf8.allSatisfy({ (48...57).contains($0) }),
                  let phone = fields["phone"] as? String, Self.decode(phone, lengths: 24...24) != nil,
                  let seconds = Self.integer(fields["expiresIn"]), (1...120).contains(seconds) else { return }
            deadline = min(deadline, lastTime + Double(seconds) * 1_000)
            wallDeadline = min(wallDeadline, Date().addingTimeInterval(Double(seconds)))
            member = phone
            display(.confirming, code: code)
        case "chat.phone.on":
            guard view?.state == .approving, dispatched, fields.count == 4,
                  let member, fields["phone"] as? String == member, let remote = fields["remote"] as? NSNumber,
                  CFGetTypeID(remote) == CFBooleanGetTypeID(), remote.boolValue == view?.remote,
                  !remote.boolValue || owner?.host == true else { cancel(); return }
            writing = nil
            if !remote.boolValue { pairingKey = nil }
            display(.linked, remote: remote.boolValue)
        case "chat.phone.control":
            guard view?.state == .linked, view?.remote == true, owner?.host == true,
                  let member, fields.count == 5, fields["phone"] as? String == member,
                  writing == nil, let next = Self.integer(fields["seq"]), sequence < 9_007_199_254_740_991,
                  next == sequence + 1, let box = fields["box"] as? String,
                  let command = open(box, phone: member, sequence: next), valid() else { cancel(); return }
            sequence = next
            let timely = lastCommand.map { lastTime - $0 >= 750 } ?? true
            lastCommand = lastTime
            let accepted = timely && perform(command)
            guard self.pair == pair, valid() else { return }
            emit(["kind": "chat.phone.result", "pair": pair, "phone": member, "seq": next, "ok": accepted])
        case "chat.phone.off":
            if fields.count == 2 { clear(revoke: false) }
        default: return
        }
    }

    private func open(_ box: String, phone: String, sequence: Int64) -> Command? {
        let aad = Data("vortx/watch-party/phone/control/v1\n\(generation)\n\(phone)\n\(sequence)".utf8)
        guard let pairingKey, let bytes = Self.decode(box, lengths: 43...50),
              let sealed = try? AES.GCM.SealedBox(combined: bytes),
              var clear = try? AES.GCM.open(sealed, using: pairingKey, authenticating: aad) else { return nil }
        defer { clear.resetBytes(in: 0..<clear.count) }
        guard let text = String(data: clear, encoding: .utf8) else { return nil }
        return Command(rawValue: text)
    }

    private static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID(),
              !CFNumberIsFloatType(number) else { return nil }
        return number.int64Value
    }

    private static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func decode(_ value: String, lengths: ClosedRange<Int>) -> Data? {
        guard lengths.contains(value.utf8.count) else { return nil }
        var base = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base += String(repeating: "=", count: (4 - base.utf8.count % 4) % 4)
        guard let bytes = Data(base64Encoded: base), encode(bytes) == value else { return nil }
        return bytes
    }
}

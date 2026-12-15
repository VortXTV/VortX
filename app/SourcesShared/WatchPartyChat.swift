import CryptoKit
import Foundation

/// The chat key is separate from playback control and derives only from this room's invite key.
struct WatchPartyChatWire: CustomStringConvertible {
    static let maximumSequence: Int64 = 9_007_199_254_740_991
    private let room: String
    private let key: SymmetricKey
    var description: String { "WatchPartyChatWire(redacted)" }

    init?(roomKey: Data, roomGeneration: String) {
        guard roomKey.count == 32, Self.token(roomGeneration, length: 22...128) else { return nil }
        room = roomGeneration
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: roomKey),
            salt: Data(roomGeneration.utf8), info: Data("vortx/watch-party/chat/key/v1".utf8), outputByteCount: 32)
    }

    static func senderID(_ value: String) -> Bool { token(value, length: 24...24) }

    private static func token(_ value: String, length: ClosedRange<Int>) -> Bool {
        length.contains(value.utf8.count) && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    private static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private func context(sender: String, sequence: Int64) -> Data? {
        guard Self.senderID(sender), (1...Self.maximumSequence).contains(sequence) else { return nil }
        return Data("vortx/watch-party/chat/message/v1\n\(room)\n\(sender)\n\(sequence)".utf8)
    }

    // Apply the same limits to authenticated incoming text. Never make a message an invite or link.
    // The optional name travels inside the same encrypted v1 text. It never confers a role.
    static func nickname(_ raw: String) -> String? {
        guard raw.utf8.count <= 512 else { return nil }
        let name = raw.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.utf8.count <= 48, (1...20).contains(name.unicodeScalars.count),
              name.range(of: #"\A[\p{L}\p{Nd}][\p{L}\p{Nd}\p{M} _-]*\z"#, options: .regularExpression) != nil,
              name.range(of: #"\p{Nd}{7}"#, options: .regularExpression) == nil,
              !["you", "host", "guest", "member", "party member", "system", "admin", "moderator", "vortx"]
                .contains(name.lowercased()) else { return nil }
        return name
    }

    static func message(_ text: String, nickname: String?) -> String? {
        guard safe(text) else { return nil }
        guard let nickname else { return text }
        guard Self.nickname(nickname)?.utf8.elementsEqual(nickname.utf8) == true else { return nil }
        let result = "【\(nickname)】 \(text)"
        return safe(result) ? result : nil
    }

    static func parts(_ text: String) -> (nickname: String?, body: String) {
        if text.hasPrefix("【"), let end = text.range(of: "】 ") {
            let label = String(text[text.index(after: text.startIndex)..<end.lowerBound])
            let body = String(text[end.upperBound...])
            if message(body, nickname: label)?.utf8.elementsEqual(text.utf8) == true { return (label, body) }
        }
        return (nil, text)
    }

    private static func safe(_ text: String) -> Bool {
        guard (1...240).contains(text.utf8.count) else { return false }
        let normalized = text.precomposedStringWithCompatibilityMapping
        guard normalized.unicodeScalars.contains(where: { !$0.properties.isWhitespace }),
              normalized.unicodeScalars.allSatisfy({ scalar in
                  switch scalar.properties.generalCategory {
                  case .control, .format, .lineSeparator, .paragraphSeparator: return false
                  default: return !"/\\@:#=%\u{FFFD}".unicodeScalars.contains(scalar)
                  }
              }) else { return false }
        return normalized.range(of: #"[A-Za-z0-9_-]{22,}|[0-9]{7,}|[\p{L}\p{N}][.。][\p{L}\p{N}]"#,
                                options: .regularExpression) == nil
    }

    func seal(_ text: String, sender: String, sequence: Int64) -> String? {
        guard Self.safe(text), let aad = context(sender: sender, sequence: sequence) else { return nil }
        var clear = Data(text.utf8)
        defer { clear.resetBytes(in: 0..<clear.count) }
        guard let box = try? AES.GCM.seal(clear, using: key, authenticating: aad),
              let combined = box.combined else { return nil }
        return Self.encode(combined)
    }

    func open(_ ciphertext: String, sender: String, sequence: Int64) -> String? {
        guard Self.token(ciphertext, length: 39...358),
              let aad = context(sender: sender, sequence: sequence) else { return nil }
        var encoded = ciphertext.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.utf8.count % 4) % 4)
        guard let bytes = Data(base64Encoded: encoded), (29...268).contains(bytes.count),
              Self.encode(bytes) == ciphertext, let box = try? AES.GCM.SealedBox(combined: bytes),
              var clear = try? AES.GCM.open(box, using: key, authenticating: aad) else { return nil }
        defer { clear.resetBytes(in: 0..<clear.count) }
        guard let text = String(data: clear, encoding: .utf8), Self.safe(text) else { return nil }
        return text
    }
}

/// One ordered socket. The owner supplies access only for a live, eligible foreground profile.
/// Consent, message sequences and failures never confer playback or lease authority.
@MainActor
final class WatchPartyChat {
    struct Access: Equatable {
        let profileGeneration: UUID
        let canWrite: Bool
    }

    enum Mode { case off, enabling, on, muting }

    @MainActor
    final class Line: Identifiable, CustomStringConvertible {
        nonisolated let id = UUID()
        let mine: Bool
        fileprivate let at: Double
        fileprivate(set) var text: String
        nonisolated var description: String { "WatchPartyChatLine(redacted)" }

        fileprivate init(text: String, mine: Bool, at: Double) {
            self.text = text
            self.mine = mine
            self.at = at
        }
    }

    struct View: CustomStringConvertible {
        let ticket: UUID
        let mode: Mode
        let canWrite: Bool
        let lines: [Line]
        var description: String { "WatchPartyChatView(redacted)" }
    }

    struct Outbound: CustomStringConvertible {
        let data: Data
        let isMessage: Bool
        let isMute: Bool
        fileprivate let id = UUID()
        var description: String { "WatchPartyChatOutbound(redacted)" }
    }

    private let sender: String
    private let accountID: String
    private let profileID: String
    private let now: () -> Double
    private let access: () -> Access?
    private let send: (Outbound) -> Void
    private let show: (View?) -> Void
    private var wire: WatchPartyChatWire?
    private var grant: Access?
    private var ticket = UUID()
    private var mode = Mode.off
    private var lines = [Line]()
    private var lastTime = 0.0
    private var changedAt = 0.0
    private var lastSent = 0.0
    private var sent: Int64 = 0
    private var received = [String: Int64]()
    private var settingID: UUID?
    private var pendingMessage: (id: UUID, ciphertext: String)?

    init?(sender: String, roomGeneration: String, roomKey: Data, accountID: String, profileID: UUID,
          now: @escaping () -> Double, access: @escaping () -> Access?,
          send: @escaping (Outbound) -> Void, show: @escaping (View?) -> Void) {
        guard WatchPartyChatWire.senderID(sender), !accountID.isEmpty,
              let wire = WatchPartyChatWire(roomKey: roomKey, roomGeneration: roomGeneration) else { return nil }
        self.sender = sender
        self.accountID = accountID.precomposedStringWithCompatibilityMapping
        self.profileID = profileID.uuidString
        self.wire = wire
        self.now = now
        self.access = access
        self.send = send
        self.show = show
    }

    private func anonymous(_ text: String) -> Bool {
        guard (1...240).contains(text.utf8.count) else { return false }
        let normalized = text.precomposedStringWithCompatibilityMapping
        return normalized.range(of: accountID, options: .caseInsensitive) == nil &&
            normalized.range(of: profileID, options: .caseInsensitive) == nil
    }

    private func display() {
        show(grant.map { View(ticket: ticket, mode: mode, canWrite: $0.canWrite, lines: lines) })
    }

    private func transition(_ next: Mode) {
        for line in lines { line.text = "" }
        lines.removeAll()
        ticket = UUID()
        mode = next
        changedAt = lastTime
        settingID = nil
        pendingMessage = nil
        display()
    }

    private func sendSetting(_ enabled: Bool) {
        let data = Data((enabled ? #"{"kind":"chat.set","enabled":true}"# : #"{"kind":"chat.set","enabled":false}"#).utf8)
        let frame = Outbound(data: data, isMessage: false, isMute: !enabled)
        settingID = frame.id
        send(frame)
    }

    func pause() {
        guard wire != nil else { return }
        grant = nil
        if mode == .on || mode == .enabling {
            transition(.muting)
            sendSetting(false)
        } else {
            ticket = UUID()
            display()
        }
    }

    func retire() {
        wire = nil
        grant = nil
        received.removeAll()
        transition(.off)
    }

    // If a grant or write failed, withdraw consent even when the original send may have succeeded.
    private func failClosed() {
        let needsMute = mode == .enabling || mode == .on
        retire()
        if needsMute { sendSetting(false) }
    }

    func update() {
        guard wire != nil else { return }
        let time = now()
        guard time.isFinite, time >= lastTime else { failClosed(); return }
        lastTime = time
        if (mode == .enabling || mode == .muting) && time - changedAt >= 5_000 {
            failClosed()
            return
        }
        let current = access()
        if grant != current {
            if grant != nil { pause() }
            guard wire != nil else { return }
            grant = current
            ticket = UUID()
            display()
        }
        if let first = lines.first, time - first.at >= 60_000 {
            while let line = lines.first, time - line.at >= 60_000 {
                line.text = ""
                lines.removeFirst()
            }
            display()
        }
    }

    func visible(_ view: View) -> Bool {
        let time = now()
        return wire != nil && view.ticket == ticket && grant != nil && access() == grant &&
            time.isFinite && time >= lastTime && view.lines.allSatisfy { time - $0.at < 60_000 }
    }

    func set(ticket: UUID, enabled: Bool) {
        update()
        guard wire != nil, grant != nil, ticket == self.ticket,
              enabled ? mode == .off : (mode == .on || mode == .enabling) else { return }
        transition(enabled ? .enabling : .muting)
        sendSetting(enabled)
    }

    private func canName(_ ticket: UUID) -> Bool {
        guard wire != nil, self.ticket == ticket, mode == .on, grant?.canWrite == true,
              access() == grant else { return false }
        return true
    }

    func nicknameKey(ticket: UUID) -> String? {
        guard canName(ticket) else { return nil }
        let scope = Data("\(accountID)\u{0}\(profileID)".utf8)
        return "vortx.party.nickname.v1." + Data(SHA256.hash(data: scope)).base64EncodedString()
    }

    func acceptedNickname(_ raw: String, ticket: UUID) -> String? {
        guard canName(ticket), let name = WatchPartyChatWire.nickname(raw), anonymous(name) else { return nil }
        return name
    }

    @discardableResult
    func write(ticket: UUID, text: String, nickname: String? = nil) -> Bool {
        update()
        guard self.ticket == ticket, mode == .on, grant?.canWrite == true,
              sent < WatchPartyChatWire.maximumSequence, sent == 0 || lastTime - lastSent >= 2_000,
              let message = WatchPartyChatWire.message(text, nickname: nickname), anonymous(message),
              let box = wire?.seal(message, sender: sender, sequence: sent + 1) else { return false }
        update()
        guard self.ticket == ticket, mode == .on, grant?.canWrite == true else { return false }
        sent += 1
        lastSent = lastTime
        let data = Data(#"{"kind":"chat.send","seq":\#(sent),"ciphertext":"\#(box)"}"#.utf8)
        let frame = Outbound(data: data, isMessage: true, isMute: false)
        pendingMessage = (frame.id, box)
        send(frame)
        return wire != nil
    }

    /// Check immediately before writing a queued frame on the original socket, after any suspension.
    func maySend(_ frame: Outbound) -> Bool {
        if frame.isMute { return settingID == frame.id }
        let time = now()
        guard wire != nil, grant != nil, access() == grant, time.isFinite, time >= lastTime else { return false }
        if frame.isMessage {
            return mode == .on && grant?.canWrite == true && pendingMessage?.id == frame.id && time - lastSent < 2_000
        }
        return mode == .enabling && settingID == frame.id && time - changedAt < 5_000
    }

    func sendFailed(_ frame: Outbound) {
        guard wire != nil, frame.id == settingID || frame.id == pendingMessage?.id else { return }
        failClosed()
    }

    func receive(_ data: Data) {
        update()
        guard wire != nil, data.count <= 1_280,
              let frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kind = frame["kind"] as? String else { return }
        // Accepted scalar values contain no colons. Count separators as well as keys so duplicate
        // fields cannot acquire a different meaning in another JSON parser.
        guard data.count(where: { $0 == 58 }) == frame.count else { return }
        if kind == "chat.state" {
            guard frame.count == 2, let value = frame["enabled"] as? NSNumber,
                  CFGetTypeID(value) == CFBooleanGetTypeID() else { return }
            if value.boolValue {
                if mode == .enabling, grant != nil { transition(.on) }
            } else if mode != .off {
                transition(.off)
            }
            return
        }
        guard kind == "chat.message", frame.count == 4, mode == .on, grant != nil,
              let peer = frame["sender"] as? String, WatchPartyChatWire.senderID(peer),
              let number = frame["seq"] as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID(),
              !CFNumberIsFloatType(number), let box = frame["ciphertext"] as? String else { return }
        let sequence = number.int64Value
        guard sequence > (received[peer] ?? 0), received[peer] != nil || received.count < 64,
              peer != sender || (sequence == sent && pendingMessage?.ciphertext == box),
              let text = wire?.open(box, sender: peer, sequence: sequence), anonymous(text) else { return }
        let expected = ticket
        update()
        guard expected == ticket, mode == .on, grant != nil else { return }
        received[peer] = sequence
        if peer == sender { pendingMessage = nil }
        if lines.count == 8 { lines.removeFirst().text = "" }
        lines.append(Line(text: text, mine: peer == sender, at: lastTime))
        display()
    }
}

import CryptoKit
import Foundation
import Security

/// One optional phone on an already authenticated, chat-enabled socket. The browser
/// never receives the playback key. Only a host-approved TV can return a sealed status.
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

    enum Choice: Equatable { case audio(Int), subtitle(Int), off }

    struct Track: Equatable, CustomStringConvertible {
        var description: String { "PhoneTrack(<private>)" }
        let id: Int
        let language: String
        let title: String
        let selected: Bool
        var forced = false

        // Never forward a raw label. A title can be a local file name or a signed address.
        var row: [Any] {
            let prefix = String(language.lowercased().prefix { $0 != "-" && $0 != "_" })
            let code = (2...3).contains(prefix.utf8.count) && prefix.utf8.allSatisfy { (97...122).contains($0) }
            let name = title.lowercased()
            var flags = selected ? 1 : 0
            if name.contains("commentary") { flags |= 2 }
            if forced || name.contains("forced") { flags |= 4 }
            if name.contains("audio description") { flags |= 8 }
            if name.contains("sdh") || name.contains("hearing impaired") { flags |= 16 }
            return [code ? prefix : "und", flags]
        }
    }

    struct TV {
        enum State: String { case playing, paused, buffering }
        let load: UUID
        let state: State
        let position: Int64
        let duration: Int64
        let audio: [Track]
        let subtitles: [Track]
        let off: Bool
        let select: @MainActor (Choice) -> Bool

        var available: Bool {
            (1...86_400_000).contains(duration) && position >= 0 && position < duration &&
                audio.filter(\.selected).count <= 1 && subtitles.filter(\.selected).count <= (off ? 0 : 1)
        }
    }

    private struct Menu {
        let token: String
        let load: UUID
        let audio: [Track]
        let subtitles: [Track]
        let off: Bool
        let expires: Double
        let wall: Date

        static func choices(_ tracks: [Track]) -> [Track] {
            let groups = Dictionary(grouping: tracks, by: \.id)
            let allowed = tracks.filter { $0.id >= 0 && groups[$0.id]?.count == 1 }
            var result = Array(allowed.prefix(20))
            if let selected = allowed.dropFirst(20).first(where: \.selected) { result[19] = selected }
            return result
        }

        func current(_ tv: TV, now: Double) -> Bool {
            now < expires && Date() < wall && tv.available && load == tv.load && off == tv.off &&
                audio == tv.audio && subtitles == tv.subtitles
        }

        func choice(_ command: String) -> Choice? {
            guard command.hasPrefix("pick:\(token):") else { return nil }
            let row = command.suffix(3)
            if row == "off" { return .off }
            guard row.first == "a" || row.first == "s",
                  row.suffix(2).utf8.allSatisfy({ (48...57).contains($0) }),
                  let index = Int(row.suffix(2)) else { return nil }
            let choices = Self.choices(row.first == "a" ? audio : subtitles)
            guard choices.indices.contains(index) else { return nil }
            return row.first == "a" ? .audio(choices[index].id) : .subtitle(choices[index].id)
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
        fileprivate let status: Bool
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
    private let tv: (@MainActor () -> TV?)?
    private var menu: Menu?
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
    private var advertisement: UUID?
    private var writing: (id: UUID, read: Bool)?
    private var dispatched = false

    init?(roomID: String, roomGeneration: String, roomKey: Data, now: @escaping () -> Double,
          access: @escaping () -> Access?, perform: @escaping (Command) -> Bool,
          send: @escaping (Outbound) -> Void, show: @escaping (View?) -> Void,
          tv: (@MainActor () -> TV?)? = nil) {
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
        self.tv = tv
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

    func forgetTV() { menu = nil }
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
        forgetTV()
        lastCommand = nil
        advertisement = nil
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

    private func emit(_ fields: [String: Any], cancellation: Bool = false, read: Bool = false,
                      advertise: Bool = false) {
        guard let bytes = try? JSONSerialization.data(withJSONObject: fields) else { return }
        let frame = Outbound(data: bytes, cancellation: cancellation, status: read && fields["box"] != nil)
        // The browser can send Play as soon as approval arrives, before this optional notice is sent.
        if advertise { advertisement = frame.id }
        else if !cancellation { writing = (frame.id, read); dispatched = false }
        send(frame)
    }

    /// Queued writes are still bound to their socket by the caller. Revocation must be
    /// allowed even after local consent is withdrawn. Every other grant is checked again.
    func maySend(_ frame: Outbound) -> Bool {
        if frame.cancellation { return true }
        if frame.id == advertisement {
            advertisement = nil
            return view?.state == .linked && view?.remote == true && valid()
        }
        guard frame.id == writing?.id, !dispatched, valid() else { return false }
        if frame.status {
            guard let menu, let fresh = tv?(), valid(), menu.current(fresh, now: lastTime) else { return false }
        }
        dispatched = true
        return true
    }

    func sent(_ frame: Outbound) {
        if writing?.id == frame.id { writing = nil }
    }

    func sendFailed(_ frame: Outbound) {
        guard writing?.id == frame.id else { return }
        // A queued status can go stale behind a chat write. Refuse that read only.
        // Once a frame reached the socket, its delivery is uncertain and we must revoke.
        guard frame.status, !dispatched, valid(), view?.state == .linked, view?.remote == true,
              let pair, let member else { cancel(); return }
        forgetTV()
        emit(["kind": "chat.phone.result", "pair": pair, "phone": member, "seq": sequence, "ok": false], read: true)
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
            if remote.boolValue, tv != nil, valid() {
                emit(["kind": "chat.phone.tv", "pair": pair, "phone": member], advertise: true)
            }
        case "chat.phone.control":
            guard view?.state == .linked, view?.remote == true, owner?.host == true,
                  let member, fields.count == 5, fields["phone"] as? String == member,
                  writing == nil || writing?.read == true,
                  let next = Self.integer(fields["seq"]), sequence < 9_007_199_254_740_991,
                  next == sequence + 1, let box = fields["box"] as? String,
                  let command = open(box, phone: member, sequence: next), valid() else { cancel(); return }
            // A resumed phone can retire a pending status read while its reply is queued.
            // Drop an unsent menu and ignore late callbacks. Playback writes must still finish.
            if writing != nil {
                if !dispatched { forgetTV() }
                writing = nil
            }
            sequence = next
            let timely = lastCommand.map { lastTime - $0 >= 750 } ?? true
            lastCommand = lastTime
            let previous = menu
            forgetTV()
            var result: [String: Any] = ["kind": "chat.phone.result", "pair": pair, "phone": member, "seq": next]
            if let verb = Command(rawValue: command) {
                result["ok"] = timely && perform(verb)
            } else if command == "tvStatus" {
                let box = timely ? status(phone: member, sequence: next) : nil
                result["ok"] = box != nil
                result["box"] = box
            } else if command.utf8.count == 31, command.hasPrefix("pick:") {
                if timely, let previous, let choice = previous.choice(command), let fresh = tv?(),
                   valid(), previous.current(fresh, now: lastTime) {
                    result["ok"] = fresh.select(choice)
                } else { result["ok"] = false }
            } else { cancel(); return }
            guard self.pair == pair, valid() else { return }
            emit(result, read: command == "tvStatus")
        case "chat.phone.off":
            if fields.count == 2 { clear(revoke: false) }
        default: return
        }
    }

    private func status(phone: String, sequence: Int64) -> String? {
        guard let pairingKey, let fresh = tv?(), fresh.available, valid() else { return nil }
        var bytes = Data(count: 16)
        guard bytes.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }) == errSecSuccess
        else { return nil }
        let offer = Menu(token: Self.encode(bytes), load: fresh.load, audio: fresh.audio, subtitles: fresh.subtitles,
                         off: fresh.off, expires: lastTime + 15_000, wall: Date().addingTimeInterval(15))
        let audio = Menu.choices(fresh.audio), subtitles = Menu.choices(fresh.subtitles)
        let payload: [String: Any] = ["menu": offer.token, "state": fresh.state.rawValue,
            "position": fresh.position, "duration": fresh.duration, "off": fresh.off,
            "audio": audio.map(\.row), "subtitles": subtitles.map(\.row),
            "more": audio.count < fresh.audio.count || subtitles.count < fresh.subtitles.count]
        let aad = Data("vortx/watch-party/phone/status/v1\n\(generation)\n\(phone)\n\(sequence)".utf8)
        guard var clear = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        defer { clear.resetBytes(in: 0..<clear.count) }
        guard clear.count <= 740, let sealed = try? AES.GCM.seal(clear, using: pairingKey, authenticating: aad).combined
        else { return nil }
        menu = offer
        return Self.encode(sealed)
    }

    private func open(_ box: String, phone: String, sequence: Int64) -> String? {
        let aad = Data("vortx/watch-party/phone/control/v1\n\(generation)\n\(phone)\n\(sequence)".utf8)
        guard let pairingKey, let bytes = Self.decode(box, lengths: 43...79),
              let sealed = try? AES.GCM.SealedBox(combined: bytes),
              var clear = try? AES.GCM.open(sealed, using: pairingKey, authenticating: aad) else { return nil }
        defer { clear.resetBytes(in: 0..<clear.count) }
        return String(data: clear, encoding: .utf8)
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

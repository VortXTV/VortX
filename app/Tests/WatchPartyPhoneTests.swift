// Standalone Swift 6 tests for the phone companion. All keys and identifiers are synthetic.
import CryptoKit
import Foundation

@main
@MainActor
struct WatchPartyPhoneTests {
    typealias Phone = WatchPartyPhone
    private static let room = String(repeating: "r", count: 32)
    private static let generation = String(repeating: "g", count: 32)
    private static let browser = String(repeating: "b", count: 24)
    private static let ticket = String(repeating: "t", count: 32)
    private static let root = Data(0..<32)
    private static var checks = 0
    private static var failures: [Int] = []

    private static func check(_ ok: Bool, line: Int = #line) {
        checks += 1
        if !ok { failures.append(line) }
    }

    private static func unpack(_ value: String) -> Data {
        var text = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.utf8.count % 4) % 4)
        return Data(base64Encoded: text) ?? Data()
    }

    private static func pack(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    @MainActor
    private final class Fixture {
        var now = 100.0
        var access: Phone.Access?
        var grant = true
        var hold = false
        var frames: [Phone.Outbound] = []
        var commands: [Phone.Command] = []
        var view: Phone.View?
        var pair = ""
        var key = Data()

        let television: Bool
        var snapshot: Phone.TV?
        var selections: [Phone.Choice] = []
        init(host: Bool = true, television: Bool = false) {
            self.television = television
            access = .init(ticket: UUID(), host: host)
        }

        func mount(_ load: UUID = UUID(), audio: [Phone.Track]? = nil) {
            let sound = audio ?? [.init(id: 74219, language: "EN-us", title: "Main", selected: true),
                                  .init(id: 75219, language: "en", title: "Commentary https://private.test/file", selected: false)]
            let sub = Phone.Track(id: 81234, language: "https://private.test", title: "Forced", selected: true)
            snapshot = Phone.TV(load: load, state: .playing, position: 81000, duration: 3605000,
                audio: sound, subtitles: [sub], off: false, select: { [weak self] in self?.selections.append($0); return true })
        }

        func read(_ seq: Int) throws -> [String: Any] {
            now += 750
            command("tvStatus", seq)
            guard let box = outbound["box"] as? String else { check(false); return [:] }
            check(outbound["ok"] as? Bool == true && box.count <= 1024 && outbound.count == 6)
            let sealed = try AES.GCM.SealedBox(combined: unpack(box))
            let aad = Data("vortx/watch-party/phone/status/v1\n\(generation)\n\(browser)\n\(seq)".utf8)
            let data = try AES.GCM.open(sealed, using: SymmetricKey(data: key), authenticating: aad)
            check((try? AES.GCM.open(sealed, using: SymmetricKey(data: root), authenticating: aad)) == nil)
            let text = String(decoding: data, as: UTF8.self)
            check(!text.contains("74219") && !text.contains("private") && !text.contains("81234"))
            return try JSONSerialization.jsonObject(with: data) as! [String: Any]
        }

        var readTV: (@MainActor () -> Phone.TV?)? {
            guard television else { return nil }
            return { [unowned self] in self.snapshot }
        }

        lazy var model: Phone = Phone(roomID: room, roomGeneration: generation, roomKey: root, now: { [unowned self] in self.now },
            access: { [unowned self] in self.access }, perform: { [unowned self] command in
                self.commands.append(command)
                return self.grant
            }, send: { [unowned self] frame in
                self.frames.append(frame)
                if !self.hold {
                    check(self.model.maySend(frame))
                    self.model.sent(frame)
                }
            }, show: { [unowned self] view in self.view = view },
            tv: readTV)!

        var outbound: [String: Any] {
            guard let data = frames.last?.data else { return [:] }
            return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        }

        var kind: String? { outbound["kind"] as? String }

        func inbound(_ name: String, _ extra: [String: Any] = [:]) {
            var object: [String: Any] = ["kind": "chat.phone." + name, "pair": pair]
            object.merge(extra) { _, new in new }
            model.receive(try! JSONSerialization.data(withJSONObject: object))
        }

        func start() {
            model.start()
            pair = outbound["pair"] as? String ?? ""
            check(kind == "chat.phone.open" && outbound.count == 2 && unpack(pair).count == 18)
            check(view?.state == .opening && view?.code == nil && view?.url == nil)
        }

        func code() {
            start()
            inbound("ticket", ["ticket": ticket, "expiresIn": 120])
            guard let url = view?.url, let fragment = url.fragment else { check(false); return }
            check(url.scheme == "https" && url.host == "party.vortx.tv" && url.path == "/chat" && url.query == nil)
            let prefix = "v=1&room=\(room)&ticket=\(ticket)&key="
            check(fragment.hasPrefix(prefix) && fragment.count == prefix.count + 43)
            key = unpack(String(fragment.dropFirst(prefix.count)))
            check(key.count == 32 && key != root && !fragment.contains(pack(root)))
            check(!String(describing: view).contains(fragment) && !String(describing: frames).contains(pair))
        }

        func pending() {
            code()
            let displayed = view
            inbound("pending", ["phone": browser, "code": "012345", "expiresIn": 90])
            check(displayed?.url == nil && view?.state == .confirming && view?.code == "012345")
        }

        func approve(_ remote: Bool) {
            let displayed = view
            model.approve(ticket: displayed!.ticket, remote: remote)
            check(displayed?.code == nil && view?.state == .approving)
            check(kind == "chat.phone.approve" && outbound.count == 6 &&
                  outbound["phone"] as? String == browser && outbound["code"] as? String == "012345" &&
                  outbound["remote"] as? Bool == remote)
        }

        func linked(remote: Bool = true) {
            pending()
            approve(remote)
            inbound("on", ["remote": remote, "phone": browser])
            check(view?.state == .linked && view?.remote == remote && view?.url == nil && view?.code == nil)
        }

        func command(_ name: String, _ seq: Int, generationID: String = generation, sender: String = browser,
                     alter: Bool = false) {
            let aad = Data("vortx/watch-party/phone/control/v1\n\(generationID)\n\(sender)\n\(seq)".utf8)
            var data = try! AES.GCM.seal(Data(name.utf8), using: SymmetricKey(data: key), authenticating: aad).combined!
            if alter { data[data.endIndex - 1] ^= 1 }
            inbound("control", ["phone": browser, "seq": seq, "box": pack(data)])
        }
    }

    private static func consent() throws {
        for host in [true, false] {
            for remote in host ? [false, true] : [false] {
                let f = Fixture(host: host)
                f.pending()
                f.model.approve(ticket: UUID(), remote: remote)
                if !host { f.model.approve(ticket: f.view!.ticket, remote: true) }
                check(f.view?.state == .confirming && f.frames.count == 1 && f.view?.host == host)
                f.approve(remote)
                let encoded = f.outbound["box"] as? String ?? ""
                check(encoded.count == 80)
                let sealed = try AES.GCM.SealedBox(combined: unpack(encoded))
                let aad = Data("vortx/watch-party/phone/open/v1\n\(generation)\n\(browser)\n\(remote ? "1" : "0")".utf8)
                let secret = try AES.GCM.open(sealed, using: SymmetricKey(data: f.key), authenticating: aad)
                let expected = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: root),
                    salt: Data(generation.utf8), info: Data("vortx/watch-party/chat/key/v1".utf8), outputByteCount: 32)
                check(secret != root && secret == expected.withUnsafeBytes { Data($0) })
                check((try? AES.GCM.open(sealed, using: SymmetricKey(data: root), authenticating: aad)) == nil)
                check((try? AES.GCM.open(sealed, using: SymmetricKey(data: f.key), authenticating: aad + Data([0]))) == nil)
                f.inbound("on", ["remote": remote, "phone": browser])
                f.model.dismiss()
                f.now += 125_000
                f.model.update()
                check(f.view?.state == .linked && f.view?.remote == remote)
                if !remote {
                    f.command("pause", 1)
                    check(f.commands.isEmpty && f.kind == "chat.phone.cancel" && f.view == nil)
                }
            }
        }
    }

    private static func lifecycle() {
        let f = Fixture()
        f.access = nil
        f.model.start()
        check(f.frames.isEmpty && f.view == nil)
        f.access = .init(ticket: UUID(), host: true)
        f.code()
        let old = f.view
        let pair = f.pair
        let key = f.key
        f.model.dismiss()
        check(old?.url == nil && f.view == nil && f.kind == "chat.phone.cancel")
        f.pending()
        check(key != f.key && pair != f.pair)
        f.inbound("off", ["pair": pair])
        check(f.view?.state == .confirming)
        let previous = f.view
        f.access = .init(ticket: UUID(), host: true)
        f.model.approve(ticket: previous!.ticket, remote: true)
        check(f.view == nil && f.kind == "chat.phone.cancel" && previous?.code == nil)
        f.code()
        f.now += 119_500
        f.inbound("pending", ["phone": browser, "code": "012345", "expiresIn": 120])
        f.now += 500
        f.model.update()
        check(f.view == nil && f.kind == "chat.phone.cancel")
        f.pending()
        f.now += 90_000
        f.model.approve(ticket: f.view!.ticket, remote: false)
        check(f.view == nil && f.kind == "chat.phone.cancel")
        f.linked()
        f.now -= 1
        f.command("play", 1)
        check(f.view == nil && f.commands.isEmpty)
        f.now += 1
        f.linked()
        f.inbound("off")
        check(f.view == nil && f.kind == "chat.phone.approve")
        f.linked()
        f.access = nil
        f.model.update()
        check(f.view == nil && f.kind == "chat.phone.cancel")
        f.access = .init(ticket: UUID(), host: true)
        f.linked()
        f.model.retire()
        f.model.start()
        check(f.view == nil && f.kind == "chat.phone.approve")
    }

    private static func malformed() {
        let f = Fixture()
        f.start()
        for length in [119, 121, -1] { f.inbound("ticket", ["ticket": ticket, "expiresIn": length]) }
        f.inbound("ticket", ["ticket": ticket + "=", "expiresIn": 120])
        f.inbound("ticket", ["ticket": ticket, "expiresIn": 120, "other": 1])
        f.inbound("ticket", ["ticket": ticket, "expiresIn": 120, "pair": "wrong"])
        f.model.receive(Data(#"{"kind":"chat.phone.ticket","pair":"\#(f.pair)","expiresIn":120,"expiresIn":120,"ticket":"\#(ticket)"}"#.utf8))
        check(f.view?.state == .opening && f.view?.url == nil)
        f.inbound("ticket", ["ticket": ticket, "expiresIn": 120])
        for value: Any in [123456, "12345", "1234567", "1A3456", "１２３４５６", true] as [Any] {
            f.inbound("pending", ["phone": browser, "code": value, "expiresIn": 120])
        }
        for lifetime: Any in [true, 0.5, 0, 121] as [Any] {
            f.inbound("pending", ["phone": browser, "code": "123456", "expiresIn": lifetime])
        }
        check(f.view?.state == .code)
        f.inbound("on", ["phone": browser, "remote": false])
        check(f.view == nil && f.kind == "chat.phone.cancel")
        for receipt in [true, 0, "false"] as [Any] {
            f.pending()
            f.approve(false)
            f.inbound("on", ["phone": browser, "remote": receipt])
            check(f.view == nil && f.kind == "chat.phone.cancel")
        }
        f.pending()
        f.approve(true)
        f.inbound("on", ["phone": String(repeating: "x", count: 24), "remote": true])
        check(f.view == nil && f.kind == "chat.phone.cancel")
    }

    private static func writeOrder() {
        let queued = Fixture()
        queued.hold = true
        queued.start()
        let opening = queued.frames.last!
        queued.inbound("ticket", ["ticket": ticket, "expiresIn": 120])
        check(queued.view?.state == .opening)
        queued.model.cancel()
        check(!queued.model.maySend(opening) && queued.model.maySend(queued.frames.last!))
        queued.hold = false
        queued.pending()
        queued.hold = true
        queued.approve(true)
        let approval = queued.frames.last!
        queued.access = nil
        check(!queued.model.maySend(approval) && queued.view == nil)
        queued.access = .init(ticket: UUID(), host: true)
        queued.hold = false
        queued.linked()
        queued.model.sendFailed(approval)
        check(queued.view?.state == .linked)
        queued.hold = true
        queued.command("play", 1)
        let result = queued.frames.last!
        check(queued.model.maySend(result) && !queued.model.maySend(result))
        queued.now += 750
        queued.command("pause", 2)
        check(queued.view == nil && queued.commands == [.play])
        let failed = Fixture()
        failed.hold = true
        failed.start()
        failed.model.sendFailed(failed.frames.last!)
        check(failed.view == nil && failed.kind == "chat.phone.cancel")
    }

    private static func controls() {
        let f = Fixture()
        f.linked()
        for (index, command) in [Phone.Command.play, .pause, .back10, .forward10].enumerated() {
            f.now += 750
            f.command(command.rawValue, index + 1)
            check(f.commands.last == command && f.kind == "chat.phone.result" && f.outbound.count == 5 &&
                  f.outbound["ok"] as? Bool == true && f.outbound["seq"] as? Int == index + 1)
        }
        f.now += 749
        f.command("pause", 5)
        check(f.commands.count == 4 && f.outbound["ok"] as? Bool == false)
        f.now += 750
        f.grant = false
        f.command("pause", 6)
        check(f.commands.count == 5 && f.outbound["ok"] as? Bool == false && f.view?.state == .linked)
        f.command("pause", 6)
        check(f.commands.count == 5 && f.view == nil && f.kind == "chat.phone.cancel")
        for mode in ["sender", "generation", "tamper", "gap", "arbitrary", "role"] {
            let bad = Fixture()
            bad.linked()
            if mode == "role" { bad.access = .init(ticket: bad.access!.ticket, host: false) }
            bad.command(mode == "arbitrary" ? "restart" : "play", mode == "gap" ? 2 : 1,
                        generationID: mode == "generation" ? "other" : generation,
                        sender: mode == "sender" ? "other" : browser, alter: mode == "tamper")
            check(bad.commands.isEmpty && bad.view == nil && bad.kind == "chat.phone.cancel")
        }
        check(Phone.Command.back10.position(current: 5, duration: 50, seekable: true) == 0)
        check(Phone.Command.back10.position(current: 20, duration: 50, seekable: false) == nil)
        check(Phone.Command.forward10.position(current: 38, duration: 50, seekable: true) == 45)
        check(Phone.Command.forward10.position(current: 46, duration: 50, seekable: true) == nil)
        check(Phone.Command.forward10.position(current: 8, duration: 10, seekable: true) == 9)
        check(Phone.Command.play.position(current: 2, duration: 10, seekable: false) == 2)
        for time in [-1, .infinity, .nan, 20, 90_000] as [Double] {
            check(Phone.Command.pause.position(current: time, duration: 20, seekable: true) == nil)
            check(Phone.Command.play.position(current: 1, duration: time, seekable: true) == (time > 1 && time.isFinite ? 1 : nil))
        }
    }

    private static func tvTracks() throws {
        for (row, expected) in [("a01", Phone.Choice.audio(75219)), ("s00", .subtitle(81234)), ("off", .off)] {
            let f = Fixture(television: true)
            f.mount()
            f.linked()
            check(f.kind == "chat.phone.tv" && f.outbound.count == 3)
            let data = try f.read(1)
            let audio = data["audio"] as! [[Any]], subtitles = data["subtitles"] as! [[Any]]
            check(data["state"] as? String == "playing" && data["duration"] as? Int == 3605000 &&
                  data["position"] as? Int == 81000 && data["off"] as? Bool == false)
            check(audio.count == 2 && audio[0][0] as? String == "en" && audio[0][1] as? Int == 1 &&
                  audio[1][1] as? Int == 2 && subtitles[0][0] as? String == "und" && subtitles[0][1] as? Int == 5)
            let menu = data["menu"] as! String
            check(unpack(menu).count == 16)
            let pick = "pick:\(menu):\(row)"
            f.now += 750
            f.command(pick, 2)
            check(f.selections == [expected] && f.commands.isEmpty && f.outbound["ok"] as? Bool == true)
            f.now += 750
            f.command(pick, 3)
            check(f.selections == [expected] && f.outbound["ok"] as? Bool == false)
        }
        for change in ["load", "inventory", "expiry", "revoked", "role", "empty", "fresh", "scope", "index", "gap"] {
            let f = Fixture(television: true)
            let id = UUID()
            f.mount(id)
            f.linked()
            let data = try f.read(1)
            let menu = data["menu"] as! String
            switch change {
            case "load": f.mount()
            case "inventory": f.mount(id, audio: [.init(id: 74219, language: "de", title: "Changed", selected: true)])
            case "expiry": f.now += 15_000
            case "revoked": f.access = nil
            case "role": f.access = .init(ticket: f.access!.ticket, host: false)
            case "empty": f.snapshot = nil
            case "fresh": _ = try f.read(2)
            default: break
            }
            f.now += 750
            f.command("pick:\(menu):" + (change == "index" ? "a99" : "a00"),
                      change == "fresh" || change == "gap" ? 3 : 2, generationID: change == "scope" ? "wrong" : generation)
            check(f.selections.isEmpty && f.outbound["ok"] as? Bool != true)
        }
        for host in [true, false] {
            let f = Fixture(host: host, television: true)
            f.mount()
            f.linked(remote: false)
            check(f.kind == "chat.phone.approve")
            f.command("tvStatus", 1)
            check(f.outbound["box"] == nil && f.selections.isEmpty && f.kind == "chat.phone.cancel")
        }
        let many = Fixture(television: true)
        many.mount(audio: (0..<50).map { .init(id: $0, language: "eng", title: "", selected: $0 == 49) })
        many.linked()
        let data = try many.read(1)
        let rows = data["audio"] as! [[Any]]
        check(rows.count == 20 && rows.last?[1] as? Int == 1 && data["more"] as? Bool == true)
        let fast = Fixture(television: true)
        fast.mount()
        fast.pending()
        fast.approve(true)
        fast.hold = true
        fast.inbound("on", ["remote": true, "phone": browser])
        let announcement = fast.frames.last!
        fast.command("play", 1)
        check(fast.kind == "chat.phone.result" && fast.commands == [.play] && fast.view?.state == .linked)
        check(fast.model.maySend(announcement) && !fast.model.maySend(announcement))
        for change in ["load", "expiry", "unavailable", "forgotten", "revoked", "socket"] {
            let old = Fixture(television: true)
            old.mount()
            old.linked()
            old.hold = true
            old.command("tvStatus", 1)
            let frame = old.frames.last!
            switch change {
            case "load": old.mount()
            case "expiry": old.now += 15_000
            case "unavailable": old.snapshot = nil
            case "forgotten": old.model.forgetTV()
            case "revoked": old.access = nil
            default: break
            }
            check(old.model.maySend(frame) == (change == "socket"))
            old.model.sendFailed(frame)
            if change == "revoked" || change == "socket" {
                check(old.view == nil && old.kind == "chat.phone.cancel")
                continue
            }
            check(old.view?.state == .linked && old.kind == "chat.phone.result" &&
                  old.outbound["seq"] as? Int == 1 && old.outbound["ok"] as? Bool == false &&
                  old.outbound["box"] == nil && old.outbound.count == 5)
            guard old.view?.state == .linked else { continue }
            let replacement = old.frames.last!
            check(!old.model.maySend(frame) && old.model.maySend(replacement))
            old.model.sent(replacement)
            old.hold = false
            old.mount()
            let fresh = try old.read(2)
            check(fresh["menu"] != nil && old.view?.state == .linked)
        }
    }

    private static func resumedRead() throws {
        for state in ["queued", "onWire", "unavailable", "stale", "refresh", "pick", "gap", "repeat", "tampered"] {
            let f = Fixture(television: true)
            f.mount()
            f.linked()
            f.hold = true
            var menu = ""
            if state == "unavailable" {
                f.snapshot = nil
                f.command("tvStatus", 1)
                f.mount()
            } else {
                menu = try f.read(1)["menu"] as! String
            }
            if state == "stale" {
                f.model.forgetTV()
                let stale = f.frames.last!
                check(!f.model.maySend(stale))
                f.model.sendFailed(stale)
            }
            let old = f.frames.last!
            if state == "onWire" { check(f.model.maySend(old)) }

            // On resume the relay drops an outstanding read but retains its sequence number.
            f.now += 750
            let verb = state == "refresh" ? "tvStatus" : state == "pick" ? "pick:\(menu):a01" : "play"
            f.command(verb, state == "gap" ? 3 : state == "repeat" ? 1 : 2, alter: state == "tampered")
            if ["gap", "repeat", "tampered"].contains(state) {
                check(f.view == nil && f.commands.isEmpty && f.kind == "chat.phone.cancel")
                continue
            }
            check(f.view?.state == .linked && f.kind == "chat.phone.result" && f.outbound["seq"] as? Int == 2)
            guard f.view?.state == .linked else { continue }
            check(f.commands == (verb == "play" ? [.play] : []) && f.selections.isEmpty)
            check(f.outbound["ok"] as? Bool == (state != "pick"))
            let current = f.frames.last!
            check(!f.model.maySend(old))
            f.model.sendFailed(old)
            f.model.sent(old)
            check(f.view?.state == .linked && f.model.maySend(current) && !f.model.maySend(current))
            f.model.sent(current)
            f.hold = false
            f.now += 750
            f.command("pause", 3)
            check(f.commands.last == .pause && f.view?.state == .linked)
        }
    }

    static func main() throws {
        try consent()
        lifecycle()
        malformed()
        writeOrder()
        controls()
        try tvTracks()
        try resumedRead()
        let unavailable = Fixture()
        unavailable.linked()
        unavailable.command("tvStatus", 1)
        check(unavailable.kind == "chat.phone.result" && unavailable.outbound["ok"] as? Bool == false &&
              unavailable.outbound["box"] == nil && unavailable.commands.isEmpty && unavailable.view?.state == .linked)
        if !failures.isEmpty {
            print("WatchPartyPhone failures on lines \(failures)")
            exit(1)
        }
        print("WatchPartyPhone: \(checks) checks passed")
    }
}

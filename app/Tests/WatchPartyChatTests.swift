// Standalone Swift 6 regressions. Compile with app/SourcesShared/WatchPartyChat.swift.
// The only key, sender IDs, room and messages used here are synthetic.
import CryptoKit
import Foundation

@main
@MainActor
struct WatchPartyChatTests {
    private static let key = Data(0..<32)
    private static let room = String(repeating: "R", count: 32)
    private static let peer = String(repeating: "P", count: 24)
    private static let sender = String(repeating: "S", count: 24)
    private static let wire = WatchPartyChatWire(roomKey: key, roomGeneration: room)!
    private static var checks = 0
    private static var failures = [Int]()

    private static func check(_ ok: Bool, line: Int = #line) {
        checks += 1
        if !ok { failures.append(line) }
    }

    @MainActor
    private final class Fixture {
        var time = 100.0
        var grant: WatchPartyChat.Access? = .init(profileGeneration: UUID(), canWrite: true)
        var frames = [WatchPartyChat.Outbound]()
        var view: WatchPartyChat.View?
        lazy var chat = WatchPartyChat(sender: sender, roomGeneration: room, roomKey: key,
            accountID: "privateID", profileID: UUID(), now: { [unowned self] in self.time },
            access: { [unowned self] in self.grant }, send: { [unowned self] in self.frames.append($0) },
            show: { [unowned self] in self.view = $0 })!

        func ack(_ enabled: Bool) {
            chat.receive(Data(#"{"kind":"chat.state","enabled":\#(enabled)}"#.utf8))
        }

        func enable() {
            chat.update()
            chat.set(ticket: view!.ticket, enabled: true)
            ack(true)
        }

        func receive(_ text: String, from author: String = peer, seq: Int64) {
            let box = wire.seal(text, sender: author, sequence: seq)!
            echo(box, from: author, seq: seq)
        }

        func echo(_ box: String, from author: String = peer, seq: Int64) {
            let frame = #"{"kind":"chat.message","sender":"\#(author)","seq":\#(seq),"ciphertext":"\#(box)"}"#
            chat.receive(Data(frame.utf8))
        }
    }

    static func main() throws {
        try codec()
        content()
        try namedMessages()
        try consentAndEcho()
        cancellation()
        accessAndExpiry()
        invalidFrames()
        replays()
        if !failures.isEmpty {
            print("WatchPartyChat failures on lines \(failures)")
            exit(1)
        }
        print("WatchPartyChat passed \(checks) checks")
    }

    private static func codec() throws {
        // Sealed by the Android WatchPartyChatWire with the key, room and peer above, seq 7.
        let android = "U7eUF2Ol4FCz3lyl26_IFECk1sTq_MPcDTmUO8Il-8ktDeytSdCIYNGztPASjOfEkYtkSKlGXQIZxdhL"
        let text = "Popcorn? 🍿 नमस्ते"
        check(wire.open(android, sender: peer, sequence: 7) == text)
        check(wire.open(android, sender: sender, sequence: 7) == nil)
        check(wire.open(android, sender: peer, sequence: 8) == nil)
        let other = WatchPartyChatWire(roomKey: key, roomGeneration: sender)!
        check(other.open(android, sender: peer, sequence: 7) == nil)
        let otherKey = WatchPartyChatWire(roomKey: Data(repeating: 0, count: 32), roomGeneration: room)!
        check(otherKey.open(android, sender: peer, sequence: 7) == nil)
        check(WatchPartyChatWire(roomKey: key.dropLast(), roomGeneration: room) == nil)
        for value in ["", String(repeating: "q", count: 21), String(repeating: "q", count: 129), room + "/"] {
            check(WatchPartyChatWire(roomKey: key, roomGeneration: value) == nil)
        }
        for author in ["", String(peer.dropLast()), peer + "x", String(peer.dropLast()) + "+"] {
            check(wire.seal(text, sender: author, sequence: 7) == nil)
        }
        for seq in [-1, 0, WatchPartyChatWire.maximumSequence + 1, Int64.max] {
            check(wire.seal(text, sender: peer, sequence: seq) == nil)
        }
        let a = wire.seal(text, sender: peer, sequence: 7)!
        let b = wire.seal(text, sender: peer, sequence: 7)!
        check(a != b && wire.open(a, sender: peer, sequence: 7) == text)
        let shortest = wire.seal("A", sender: peer, sequence: 1)!
        let longest = wire.seal(String(repeating: "🍿", count: 60), sender: peer, sequence: 1)!
        check(shortest.count == 39 && longest.count == 358)
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        let noncanonical = String(shortest.dropLast()) + String(alphabet[alphabet.firstIndex(of: shortest.last!)! + 1])
        for malformed in ["", shortest + "=", noncanonical, String(shortest.dropLast()), longest + "A",
                          String(shortest.dropLast()) + "/", String(shortest.dropFirst()) + "x"] {
            check(wire.open(malformed, sender: peer, sequence: 1) == nil)
        }
    }

    // Authenticate arbitrary bytes as a peer with the shared room key, bypassing the local send filter.
    private static func peerBox(_ data: Data) -> String {
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: key), salt: Data(room.utf8),
            info: Data("vortx/watch-party/chat/key/v1".utf8), outputByteCount: 32)
        let aad = Data("vortx/watch-party/chat/message/v1\n\(room)\n\(peer)\n1".utf8)
        let box = try! AES.GCM.seal(data, using: key, authenticating: aad).combined!
        return box.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func content() {
        let f = Fixture()
        f.enable()
        for text in ["", "   ", "\t", "\u{200b}", "a\nb", "\u{202e}test", "a\u{2029}b", "a\u{2028}b",
                     "https://example.invalid", "www.example.invalid", "中文。中文", "example．invalid",
                     "user@example.invalid", "vortx.tv/watch-party", "party#invite", "paste key=secret", "a\\b",
                     "１２３４５６７", "12345678-1234-1234-1234-123456789abc", room, peer,
                     String(repeating: "🍿", count: 60) + "x"] {
            check(wire.seal(text, sender: peer, sequence: 1) == nil)
            check(wire.open(peerBox(Data(text.utf8)), sender: peer, sequence: 1) == nil)
        }
        check(wire.open(peerBox(Data([0xff])), sender: peer, sequence: 1) == nil)
        for text in ["hello PRIVATEID", "prＩvateid"] {
            check(!f.chat.write(ticket: f.view!.ticket, text: text))
            f.receive(text, seq: 1)
            check(f.view!.lines.isEmpty)
        }
        f.receive("Hello there!", seq: 1)
        check(f.view!.lines.first?.text == "Hello there!")
    }

    private static func namedMessages() throws {
        for bad in ["", " ", "HoSt", "Ｐａｒｔｙ ｍｅｍｂｅｒ", "VortX", "admin", "You", "Ｇｕｅｓｔ",
                    "_name", "a@b", "a】 b", "abc\u{202e}", "hi१२३४५६७", String(repeating: "a", count: 21),
                    String(repeating: "猫", count: 17)] {
            check(WatchPartyChatWire.nickname(bad) == nil)
        }
        let nick = WatchPartyChatWire.nickname("  Ｒenée-२  ")
        check(nick == "Renée-२")
        check(WatchPartyChatWire.nickname("नमस्ते") == "नमस्ते")
        check(WatchPartyChatWire.message(" ", nickname: nick) == nil)
        check(WatchPartyChatWire.message("a.b", nickname: nick) == nil)
        let body = String(repeating: "🍿", count: 58)
        check(WatchPartyChatWire.message(body, nickname: "K")?.utf8.count == 240)
        check(WatchPartyChatWire.message(body + "b", nickname: "K") == nil)
        for raw in ["【Host】 hi", "【Ａ】 hello", "【】 body", "【R】   ", "hello"] {
            let parts = WatchPartyChatWire.parts(raw)
            check(parts.nickname == nil && parts.body == raw)
        }
        let f = Fixture()
        f.enable()
        let ticket = f.view!.ticket
        let second = Fixture()
        second.enable()
        let key = f.chat.nicknameKey(ticket: ticket)
        check(key != nil && key?.contains("privateID") == false && key != second.chat.nicknameKey(ticket: second.view!.ticket))
        check(f.chat.acceptedNickname("privateID", ticket: ticket) == nil)
        check(f.chat.acceptedNickname("Renée", ticket: UUID()) == nil)
        check(!f.chat.write(ticket: ticket, text: "hello", nickname: "privateID"))
        check(f.chat.write(ticket: ticket, text: "hello", nickname: nick))
        let frame = try JSONSerialization.jsonObject(with: f.frames.last!.data) as! [String: Any]
        check(frame.count == 3 && frame["nickname"] == nil)
        let box = frame["ciphertext"] as! String
        check(wire.open(box, sender: sender, sequence: 1) == "【Renée-२】 hello")
        f.echo(box, from: sender, seq: 1)
        let line = f.view!.lines.first!
        let parts = WatchPartyChatWire.parts(line.text)
        check(line.mine && parts.nickname == nick && parts.body == "hello")
        f.grant = nil
        check(f.chat.nicknameKey(ticket: ticket) == nil)
        f.chat.update()
        check(line.text.isEmpty)
    }

    private static func consentAndEcho() throws {
        let f = Fixture()
        f.chat.update()
        let off = f.view!
        check(off.mode == .off && off.lines.isEmpty && f.frames.isEmpty)
        f.ack(true)
        check(f.view?.mode == .off)
        f.chat.set(ticket: UUID(), enabled: true)
        check(f.frames.isEmpty)
        f.chat.set(ticket: off.ticket, enabled: true)
        let request = f.frames[0]
        check(f.chat.maySend(request) && !request.isMessage && !request.isMute)
        check(String(decoding: request.data, as: UTF8.self) == #"{"kind":"chat.set","enabled":true}"#)
        check(!f.chat.visible(off) && f.view?.mode == .enabling)
        check(!f.chat.write(ticket: f.view!.ticket, text: "Test"))
        f.receive("Before consent", seq: 1)
        f.ack(true)
        let ticket = f.view!.ticket
        f.chat.sendFailed(request)
        check(!f.chat.maySend(request) && f.view?.mode == .on && f.view?.lines.isEmpty == true)
        check(f.chat.write(ticket: ticket, text: "First"))
        let outgoing = f.frames[1]
        let frame = try JSONSerialization.jsonObject(with: outgoing.data) as! [String: Any]
        check(Set(frame.keys) == ["kind", "seq", "ciphertext"] && frame["kind"] as? String == "chat.send")
        check(frame["seq"] as? Int == 1 && f.chat.maySend(outgoing) && outgoing.isMessage && !outgoing.isMute)
        check(f.view?.lines.isEmpty == true && !String(decoding: outgoing.data, as: UTF8.self).contains("First"))
        let box = frame["ciphertext"] as! String
        check(wire.open(box, sender: sender, sequence: 1) == "First")
        f.receive("Unsent", from: sender, seq: 2)
        f.receive("Substituted", from: sender, seq: 1)
        check(f.view!.lines.isEmpty)
        f.echo(box, from: sender, seq: 1)
        f.echo(box, from: sender, seq: 1)
        f.chat.sendFailed(outgoing)
        check(f.view!.lines.count == 1 && f.view!.lines[0].mine && f.view!.lines[0].text == "First")
        check(!f.chat.maySend(outgoing) && !f.chat.visible(off))
        check(!String(reflecting: f.view!).contains("First") && !String(reflecting: f.view!.lines[0]).contains("First"))
        f.time += 1_999
        check(!f.chat.write(ticket: ticket, text: "Wait"))
        f.time += 1
        check(f.chat.write(ticket: ticket, text: "Second"))
        let second = f.frames.last!
        let held = f.view!.lines[0]
        f.chat.set(ticket: ticket, enabled: false)
        check(held.text.isEmpty && f.view!.lines.isEmpty && f.view!.mode == .muting)
        check(!f.chat.maySend(second) && f.chat.maySend(f.frames.last!) && f.frames.last!.isMute)
        f.chat.sendFailed(second)
        f.ack(false)
        f.enable()
        f.chat.sendFailed(second)
        check(f.view?.mode == .on && !f.chat.write(ticket: ticket, text: "Stale"))
        f.time += 2_000
        check(f.chat.write(ticket: f.view!.ticket, text: "Third"))
        let third = try JSONSerialization.jsonObject(with: f.frames.last!.data) as! [String: Any]
        check(third["seq"] as? Int == 3)
        f.chat.sendFailed(f.frames.last!)
        check(f.view == nil && f.frames.last!.isMute && f.chat.maySend(f.frames.last!))
    }

    private static func cancellation() {
        let f = Fixture()
        f.chat.update()
        f.chat.set(ticket: f.view!.ticket, enabled: true)
        f.chat.set(ticket: f.view!.ticket, enabled: false)
        f.ack(true)
        check(f.view?.mode == .muting && f.frames.count == 2 && !f.chat.maySend(f.frames[0]))
        f.time += 5_000
        f.chat.update()
        f.ack(true)
        check(f.view == nil)
        let waiting = Fixture()
        waiting.chat.update()
        waiting.chat.set(ticket: waiting.view!.ticket, enabled: true)
        waiting.time += 4_999
        waiting.chat.update()
        check(waiting.view?.mode == .enabling)
        waiting.time += 1
        waiting.ack(true)
        check(waiting.view == nil && waiting.frames.last!.isMute)
        for invalid in [Double.nan, Double.infinity, 99] {
            let f = Fixture()
            f.enable()
            f.receive("Bye", seq: 1)
            let line = f.view!.lines[0]
            f.time = invalid
            f.chat.update()
            check(f.view == nil && line.text.isEmpty)
        }
    }

    private static func accessAndExpiry() {
        let f = Fixture()
        f.grant = nil
        f.chat.update()
        check(f.view == nil && f.frames.isEmpty)
        f.grant = .init(profileGeneration: UUID(), canWrite: false)
        f.enable()
        check(!f.view!.canWrite && !f.chat.write(ticket: f.view!.ticket, text: "TV"))
        f.receive("Cheers", seq: 1)
        let held = f.view!
        check(!held.lines[0].mine && held.lines[0].text == "Cheers")
        f.time += 59_999
        f.chat.update()
        check(f.chat.visible(held))
        f.time += 1
        check(!f.chat.visible(held))
        f.chat.update()
        check(held.lines[0].text.isEmpty && f.view!.lines.isEmpty)
        f.receive("Replay", seq: 1)
        check(f.view!.lines.isEmpty)
        f.receive("Changing", seq: 2)
        let line = f.view!.lines[0]
        f.grant = .init(profileGeneration: UUID(), canWrite: true)
        check(!f.chat.visible(f.view!))
        f.chat.update()
        check(f.view?.mode == .muting && line.text.isEmpty)
        f.ack(false)
        check(f.view?.mode == .off)
        f.enable()
        f.receive("Replay", seq: 2)
        check(f.view!.lines.isEmpty)
        f.receive("Here", seq: 3)
        let visible = f.view!
        f.grant = nil
        f.chat.update()
        check(f.view == nil && !f.chat.visible(visible) && visible.lines[0].text.isEmpty)
        check(f.frames.last!.isMute && f.chat.maySend(f.frames.last!))
        f.chat.retire()
        f.grant = .init(profileGeneration: UUID(), canWrite: true)
        f.ack(true)
        f.chat.update()
        check(f.view == nil && !f.chat.maySend(f.frames.last!))
    }

    private static func invalidFrames() {
        let f = Fixture()
        f.chat.update()
        f.chat.set(ticket: f.view!.ticket, enabled: true)
        for invalid in ["1", #""true""#, "true,\"enabled\":true", "true,\"extra\":0", "null"] {
            f.chat.receive(Data(#"{"kind":"chat.state","enabled":\#(invalid)}"#.utf8))
            check(f.view?.mode == .enabling)
        }
        f.ack(true)
        let box = wire.seal("Good", sender: peer, sequence: 1)!
        for seq in ["1.0", "1e0", "false", "true", #""1""#, "0", "1,\"extra\":0", "1,\"seq\":1"] {
            let frame = #"{"kind":"chat.message","sender":"\#(peer)","seq":\#(seq),"ciphertext":"\#(box)"}"#
            f.chat.receive(Data(frame.utf8))
            check(f.view!.lines.isEmpty)
        }
        f.chat.receive(Data(#"{"kind":"lease.proof"}"#.utf8))
        f.echo(box + "=", seq: 1)
        f.echo(box, from: String(sender.dropLast()), seq: 1)
        f.echo(box, seq: 2)
        check(f.view!.lines.isEmpty)
        f.echo(box, seq: 1)
        check(f.view!.lines.count == 1)
    }

    private static func replays() {
        let f = Fixture()
        f.enable()
        f.receive("Start", seq: 1)
        let first = f.view!.lines[0]
        for i in 2...9 { f.receive("Next \(i)", seq: Int64(i)) }
        check(first.text.isEmpty && f.view!.lines.count == 8 && f.view!.lines[0].text == "Next 2")
        f.receive("Earlier", seq: 8)
        for i in 1...63 { f.receive("Peer \(i)", from: String(format: "%024d", i), seq: 1) }
        check(f.view!.lines.last?.text == "Peer 63")
        f.receive("Beyond limit", from: String(repeating: "T", count: 24), seq: 1)
        check(f.view!.lines.last?.text == "Peer 63")
        f.receive("Still here", seq: 10)
        let last = f.view!.lines.last!
        check(last.text == "Still here")
        f.chat.pause()
        check(f.view == nil && last.text.isEmpty && f.frames.last!.isMute)
    }
}

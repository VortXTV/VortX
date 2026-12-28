import Foundation

@main enum VideoShelfTests {
    final class Memory: UserDefaults, @unchecked Sendable {
        var storage: [String: Any] = [:]
        var revoke: (() -> Void)?
        override func object(forKey key: String) -> Any? { revoke?(); return storage[key] }
        override func set(_ value: Any?, forKey key: String) { storage[key] = value }
        override func removeObject(forKey key: String) { storage[key] = nil }
    }

    struct Viewer: Equatable {
        let account, profile: String
        let generation: Int
        var key: String { profile + "." + account }
    }

    @MainActor static func main() {
        let video = "AB_cdE-1f23", channel = "UC" + String(repeating: "A", count: 22)
        let list = "PLABCDEFGHIJK_", site = "https://www.youtube.com/"
        let watch = site + "watch?v=" + video
        let first = VideoLink(video, label: "  Café  ")!
        precondition(first.label == "Café" && first.matches("cafe") && first.matches("_cd") && !first.matches("other"))
        for input in [video, watch, watch + "&si=drop-me&t=12s", "https://youtube.com/shorts/" + video,
                      "https://m.youtube.com/live/" + video, "https://youtu.be/" + video + "?feature=shared",
                      site + "watch?utm_source=test&v=" + video] {
            precondition(VideoLink(input, label: "Café") == first && first.url?.absoluteString == watch)
        }
        for path in ["channel/" + channel, "@a.b_2-", "playlist?list=" + list] {
            let link = VideoLink(site + path + (path.contains("?") ? "&" : "?") + "si=drop-me")!
            precondition(link.url?.absoluteString == site + path)
        }
        for bad in [video + "\n", video + "#", "\t" + video, "AB_cdE-1f2", "AB_cdE-1f234", "AB_cdE-1f2K",
                    "http://youtu.be/" + video, "youtube://watch?v=" + video, "https://youtu.be.evil.invalid/" + video,
                    "https://youtube.com@evil.invalid/watch?v=" + video, "https://x@youtube.com/watch?v=" + video,
                    "https://youtube.com:443/watch?v=" + video, "https://www.youtube.com./watch?v=" + video,
                    "https://evil.invalid\\@youtube.com/watch?v=" + video, "https://youtu.be/" + video + "?v=" + video,
                    "https://youtu.be/" + video + "/", site + "watch?%76=" + video, site + "watch?V=" + video,
                    watch + "#part", watch + "&v=" + video, watch + "&si=a&si=b", watch + "&list=" + list,
                    watch + "&si=%00", watch + "&x=a", watch + "&", watch + "?t=3", watch + "&si=1=2",
                    watch + "&si=x;v=y", watch + "&si=x\u{0000}", site + "watch?&v=" + video,
                    site + "playlist?list=" + list + "&list=" + list, site + "playlist?list=PL123456789",
                    site + "playlist?list=PL" + String(repeating: "s", count: 63), site + "@ab", site + "@foo/bar",
                    site + "@" + String(repeating: "s", count: 31), site + "@foo?v=" + video,
                    site + "channel/" + channel.dropLast(), site + "channel/" + channel + "x", site + "embed/" + video] {
            precondition(VideoLink(String(bad)) == nil, "Unexpectedly accepted \(bad.debugDescription)")
        }
        for label in [watch, "hidden\u{202E}name", "line\nbreak", String(repeating: "a", count: 81)] {
            precondition(VideoLink(video, label: label) == nil)
        }
        print("PASS canonical video, channel and playlist links, tracking removal, hostile inputs and labels")

        let memory = Memory(), a = Viewer(account: "A", profile: "Main", generation: 1)
        let other = Viewer(account: "B", profile: "Main", generation: 1)
        var live: Viewer? = a
        func shelf(_ owner: Viewer) -> VideoShelf<Viewer> {
            VideoShelf(owner: owner, key: owner.key, defaults: memory, current: { live })
        }
        let mine = shelf(a), second = VideoLink("12345678901")!, third = VideoLink(site + "@xyz")!
        precondition(mine.read() == [] && mine.destination(first) == nil)
        let shared = VideoLink(watch + "&si=drop-me", label: "Café")!
        precondition(mine.apply(.save(shared), replacing: []) == [first])
        let stored = String(decoding: memory.storage[a.key] as! Data, as: UTF8.self)
        precondition(!stored.contains("drop-me") && !stored.contains("youtube"))
        precondition(mine.apply(.save(second), replacing: []) == nil, "A second window must reload")
        precondition(mine.apply(.save(VideoLink(watch)!), replacing: [first]) == nil, "Duplicate video")
        precondition(mine.apply(.save(third), replacing: [first]) == [first, third])
        precondition(mine.apply(.save(second), replacing: [first, third]) == [first, third, second])
        let saved = mine.read()!
        let pinned = mine.apply(.pin(second), replacing: saved)!
        let priority = VideoLink.group(pinned, kind: .video, search: "")
        precondition(priority.first?.pinned == true && priority.map(\.code) == [second.code, first.code])
        precondition(mine.apply(.move(first, -1), replacing: pinned) == nil, "Manual moves stay inside pin groups")
        precondition(VideoLink.group(pinned, kind: .video, search: "CAFÉ") == [first])
        precondition(mine.apply(.pin(priority[0]), replacing: pinned) == saved)
        precondition(mine.apply(.move(second, -1), replacing: saved) == [second, third, first])
        precondition(mine.apply(.move(first, 1), replacing: mine.read()) == nil)
        precondition(mine.apply(.queue(third), replacing: mine.read()) == nil)
        let queued = mine.apply(.queue(first), replacing: mine.read())!
        precondition(queued.last?.kind == .next && mine.destination(first) == nil && mine.destination(queued.last!) == first.url)
        precondition(mine.apply(.save(first), replacing: queued) == nil)
        precondition(mine.apply(.queue(queued.last!), replacing: queued) == [second, third, first])
        let queueOne = mine.apply(.queue(first), replacing: mine.read())!
        let queueTwo = mine.apply(.queue(second), replacing: queueOne)!
        precondition(queueTwo.filter { $0.kind == .next }.map(\.code) == [first.code, second.code],
                     "New queue additions must follow existing choices even if saved earlier")
        precondition(mine.apply(.queue(queueTwo.last!), replacing: queueTwo) != nil)
        let next = mine.read()!.first(where: { $0.kind == .next })!
        precondition(mine.apply(.queue(next), replacing: mine.read()) != nil)
        precondition(mine.apply(.remove(second), replacing: mine.read()) == [third, first])
        do {
            memory.revoke = { live = nil }
            let destination = mine.destination(first)
            memory.revoke = nil
            live = a
            precondition(destination == nil, "A viewer revoked during a read cannot open the result")
        }
        let bytes = memory.storage[a.key] as! Data
        precondition(!String(decoding: bytes, as: UTF8.self).contains("http") && shelf(a).read() == [third, first])
        print("PASS pinning, FIFO queue, section reorder, duplicates, stale window, revocation during open, deletion and local persistence")

        for new in [other, Viewer(account: "A", profile: "Other", generation: 1), nil,
                    Viewer(account: "A", profile: "Main", generation: 2)] {
            live = new
            precondition(mine.read() == nil && mine.destination(first) == nil)
            precondition(mine.apply(.clear, replacing: [third, first]) == nil && memory.storage[a.key] as? Data == bytes)
            if let new, new.key != a.key { precondition(shelf(new).read() == []) }
        }
        precondition(shelf(live!).read() == [third, first])
        live = a
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let full = (0..<100).map { VideoLink(String(format: "%011d", $0))! }
        memory.storage[a.key] = try! encoder.encode(full)
        precondition(mine.read() == full && mine.apply(.save(first), replacing: full) == nil)
        for invalid in ["wrong type" as Any, Data(repeating: 0, count: 131_073), try! encoder.encode(full + [first]),
                        Data(#"[{"code":"bad","kind":"video","label":"","pinned":false}]"#.utf8),
                        Data(#"[{"code":"AB_cdE-1f23","kind":"video","label":"","pinned":false,"url":"https://invalid.invalid"}]"#.utf8),
                        Data(#"[{"code":"AB_cdE-1f23","kind":"video","label":"https://invalid.invalid","pinned":false}]"#.utf8),
                        try! encoder.encode([first, first])] {
            memory.storage[a.key] = invalid
            precondition(mine.read() == nil && mine.destination(first) == nil && mine.apply(.save(first), replacing: []) == nil)
        }
        precondition(mine.apply(.clear, replacing: nil) == [] && memory.storage.isEmpty)
        precondition(mine.apply(.save(first), replacing: []) == [first] && mine.apply(.clear, replacing: [first]) == [])
        print("PASS viewer switch, account switch, revoked access, generation, damaged storage and clear")
        var failures: [String] = []
        func verify(_ passed: Bool, _ check: String) {
            if !passed { failures.append(check) }
        }

        let sharing = ["si", "feature", "t", "start", "pp", "ab_channel", "utm_source", "utm_medium",
                       "utm_campaign", "utm_term", "utm_content"]
        let value = "Az0_.-" + String(repeating: "x", count: 250)
        for key in sharing {
            let shared = watch + "&" + key + "=" + value
            verify(VideoLink(shared)?.url?.absoluteString == watch, "accept 256 bytes for " + key)
            verify(VideoLink(shared + "x") == nil && VideoLink(shared + "&" + key + "=y") == nil,
                   "reject overlong or duplicate " + key)
        }
        let long = watch + "&si=" + value + "&feature=" + value + "&pp=" + value + "&ab_channel="
        let boundary = long + String(repeating: "a", count: 1024 - long.utf8.count)
        verify(VideoLink(boundary)?.url?.absoluteString == watch && VideoLink(boundary + "x") == nil, "1024 byte boundary")
        let handle = VideoLink(site + "@My.Channel")!, alias = VideoLink(site + "@my.channel")!
        verify(handle.id == alias.id && handle.url?.absoluteString == site + "@My.Channel", "case-insensitive handle identity")
        verify(VideoLink(video.lowercased())!.id != first.id &&
               VideoLink(site + "channel/" + channel)!.id != VideoLink(site + "channel/UC" + String(repeating: "a", count: 22))!.id &&
               VideoLink(site + "playlist?list=" + list)!.id != VideoLink(site + "playlist?list=PLabcdefghijk_")!.id,
               "case-sensitive non-handle IDs")
        let supplementary = String(repeating: "🎬", count: 40)
        verify(VideoLink(video, label: "  " + supplementary + "  ")?.label == supplementary, "trim before UTF-16 length")
        for (i, unsafe) in [supplementary + "x", "youtu.be/" + video, "www.example.invalid", "WwW.example.invalid",
                            "a/b", "a\\b", "x<y", "y>z", "data:x", "File:x", "MAGNET:x", "JavaScript:x",
                            "token=abc", "a PASSWORD =x", "kEy   =y", "Auth=z", "a\u{200D}b", "a\u{2028}b",
                            "a\u{2029}b", "\tedge", "edge\t"].enumerated() {
            verify(VideoLink(video, label: unsafe) == nil, "reject unsafe label " + String(i))
        }
        verify(mine.apply(.save(handle), replacing: []) == [handle] &&
               mine.apply(.save(alias), replacing: [handle]) == nil, "handle aliases share one slot")
        _ = mine.apply(.clear, replacing: mine.read())
        _ = mine.apply(.save(first), replacing: [])
        _ = mine.apply(.save(second), replacing: mine.read())
        let firstQueued = mine.apply(.queue(first), replacing: mine.read())!
        let secondPinned = mine.apply(.pin(second), replacing: firstQueued)!.first(where: { $0.code == second.code })!
        let enqueued = mine.apply(.queue(secondPinned), replacing: mine.read())!
        verify(!enqueued.last!.pinned && VideoLink.group(enqueued, kind: .next, search: "").map(\.code) == [first.code, second.code],
               "queue ignores and clears saved pins")
        verify(mine.apply(.move(enqueued.last!, -1), replacing: enqueued)?.first?.code == second.code,
               "queued items remain explicitly reorderable")
        let beforePin = mine.read()!
        verify(mine.apply(.pin(beforePin.first!), replacing: beforePin) == nil && mine.read() == beforePin, "cannot pin inside queue")
        let legacy = Data(#"[{"code":"AB_cdE-1f23","kind":"next","label":"","pinned":false},{"code":"12345678901","kind":"next","label":"","pinned":true}]"#.utf8)
        memory.storage[a.key] = legacy
        let oldQueue = mine.read()!
        verify(VideoLink.group(oldQueue, kind: .next, search: "").map(\.code) == [first.code, second.code] &&
               mine.apply(.move(oldQueue[1], -1), replacing: oldQueue)?.first?.code == second.code,
               "a previously stored queue pin cannot change order or block a manual move")
        memory.storage[a.key] = try! encoder.encode([handle, alias])
        verify(mine.read() == nil, "stored aliases must fail closed")
        memory.storage[a.key] = Data(#"[{"code":"AB_cdE-1f23","kind":"video","label":"Token =test","pinned":false}]"#.utf8)
        verify(mine.read() == nil, "stored labels must pass the same validation as new labels")
        precondition(failures.isEmpty, failures.joined(separator: ", "))
        print("PASS shared tracking, size, label, handle identity, pin and queue contract")
    }
}

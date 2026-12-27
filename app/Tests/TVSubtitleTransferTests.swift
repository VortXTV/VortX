// Compiled by scripts/test-tv-subtitle-transfer.sh with the LAN adapter's inert drivers.
@main @MainActor private enum TVSubtitleTransferTests {
    @MainActor private final class Session {
        let listener = FakeListener()
        var timer: FakeTimer!
        var clock = 100.0
        var owner = true
        var confirmed: [TVSubtitleTransfer.File] = []
        var model: TVSubtitleTransfer!
        var peer: FakeConnection?
        let key = String(repeating: "a1", count: 32)

        init(address: String = "192.168.1.7") {
            model = TVSubtitleTransfer(dependencies: .init(clock: { self.clock },
                capability: { try .init(hex: self.key) }, ipv4: { address }, qr: { _ in
                    let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                    return context?.makeImage()
                }, listener: { bind in
                    precondition(bind == address)
                    return self.listener
                }, timer: { queue, tick, cancelled in
                    let timer = FakeTimer(queue: queue, tick: tick, cancelled: cancelled)
                    self.timer = timer
                    return timer
                }))
        }
        func start() {
            model.start(live: { self.owner }, permitsUse: { true }, confirmed: { self.confirmed.append($0) })
        }
        func deliver(_ bytes: Data, missingBytes: Int = 0) async {
            start()
            listener.emit(.ready(40_000))
            await until { self.model.qrImage != nil }
            let peer = FakeConnection()
            self.peer = peer
            listener.accept(peer)
            await until { peer.readCount == 1 }
            let headers = "POST /input HTTP/1.1\r\nHost: 192.168.1.7:40000\r\nOrigin: http://192.168.1.7:40000\r\n"
                + "Authorization: Bearer " + key + "\r\nContent-Type: application/octet-stream\r\n"
                + "Content-Length: \(bytes.count + missingBytes)\r\n\r\n"
            peer.reply(0, Data(headers.utf8) + bytes)
        }
        func finish() {
            model.cancel()
            peer?.returnAllPending()
            peer?.acknowledgeCancelled()
            listener.emit(.cancelled)
            timer?.acknowledgeCancellation()
        }
    }
    private static func until(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        precondition(condition(), "TV subtitle fixture timed out")
    }
    static func main() async {
        let valid = Data("1\n00:00:01,000 --> 00:00:02,000\n<i>Hello</i>\n\n".utf8)
        do {
            let session = Session()
            precondition(session.listener.starts == 0 && session.model.phase == .idle)
            await session.deliver(valid)
            await until { session.model.phase == .review(1) }
            precondition(session.confirmed.isEmpty && session.listener.cancels > 0 && session.model.qrImage == nil)
            let id = session.model.ticket!
            session.model.confirm(UUID())
            precondition(session.confirmed.isEmpty)
            session.model.confirm(id)
            session.model.confirm(id)
            precondition(session.confirmed.count == 1 && session.model.phase == .idle)
            let file = session.confirmed[0]
            precondition(file.source.format == "srt" && file.subtitleKey.hasPrefix("file:download:"))
            precondition(file.source.identityURL.host?.hasSuffix(".invalid") == true)
            precondition(String(decoding: file.source.data, as: UTF8.self) == "1\n00:00:01,000 --> 00:00:02,000\nHello\n\n")
            precondition(file.source.permitsUse())
            file.retire()
            precondition(!file.source.permitsUse() && file.source.preparedNativeSubtitle() == nil)
            session.finish()
            print("PASS inert until requested, TV-only single confirmation, plain local SRT and revocation")
        }
        for bytes in [Data("https://example.invalid/private.srt".utf8), Data([0x50, 0x4b, 3, 4]),
                      Data("1\n00:00:01,000 --> 00:00:02,000\n\n".utf8),
                      Data(("1\n" + String(repeating: "\n", count: 50000)).utf8)] {
            let session = Session()
            await session.deliver(bytes)
            await until { session.model.phase == .unreadable }
            precondition(session.confirmed.isEmpty && session.model.ticket == nil)
            session.finish()
        }
        print("PASS URLs, archives, empty cues and malformed framing refused before review")
        do {
            let session = Session()
            await session.deliver(Data([1, 2]), missingBytes: 3)
            await until { session.peer?.readCount == 2 }
            session.peer?.reply(1, nil, eof: true)
            await until { session.model.phase == .closed }
            precondition(session.model.ticket == nil && session.confirmed.isEmpty)
            session.finish()
            print("PASS an interrupted upload closes the ticket and enables a new code")
        }
        for action in ["cancel", "deadline", "route", "timer"] {
            let session = Session()
            await session.deliver(valid)
            await until { session.model.phase == .review(1) }
            let id = session.model.ticket!
            switch action {
            case "cancel": session.model.cancel()
            case "deadline": session.clock += 120
            case "timer":
                session.clock += 120
                session.timer.fire()
                await until { session.model.phase == .closed }
            default: session.owner = false
            }
            session.model.confirm(id)
            precondition(session.confirmed.isEmpty && session.model.ticket == nil)
            session.finish()
        }
        print("PASS Back, expiry between ticks, route retirement and timer expiry cannot confirm")
        let publicAddress = Session(address: "203.0.113.8")
        publicAddress.start()
        precondition(publicAddress.model.phase == .unavailable && publicAddress.listener.starts == 0)
        publicAddress.finish()
        print("PASS no listener on a public address")
    }
}

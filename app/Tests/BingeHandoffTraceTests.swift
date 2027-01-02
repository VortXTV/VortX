import Foundation

// The release diagnostics that time a binge handoff: the per-load lines the mpv controller writes and the
// one summary line from the end of an episode to the next episode's first frame and audio.
//
// Run: scripts/test-binge-handoff.sh

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ line: String) { lock.lock(); stored.append(line); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return stored }
}

private final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0
    func set(_ ms: UInt64) { lock.lock(); value = ms; lock.unlock() }
    var now: UInt64 { lock.lock(); defer { lock.unlock() }; return value }
}

@main
private enum BingeHandoffTraceTests {
    static func main() {
        var passed = 0
        var failed = 0
        func expect(_ condition: Bool, _ name: String) {
            if condition {
                passed += 1
            } else {
                failed += 1
                print("FAIL  \(name)")
            }
        }

        // Transport kind of one load.
        let remote = URL(string: "https://user:pass@cdn.example.test:8443/dl/secret-token/file.mkv?apikey=abc")!
        expect(PlayerLoadTransportKind.classify(remote) == .addon, "a remote add-on URL is an add-on load")
        expect(PlayerLoadTransportKind.classify(remote, resolvedFinal: true) == .final,
               "a remote URL resolved ahead of the load is a final load")
        for raw in ["http://127.0.0.1:11470/hash/0", "http://localhost:8080/x", "http://[::1]:9000/y",
                    "http://127.8.0.2/z", "http://media.localhost/w"] {
            let url = URL(string: raw)!
            expect(PlayerLoadTransportKind.classify(url) == .loopback
                       && PlayerLoadTransportKind.classify(url, resolvedFinal: true) == .loopback,
                   "a loopback host is a loopback load: \(raw)")
        }

        // loadfile issued: only the kind and a short token, with no location or credentials.
        let issued = PlayerLoadDiagnostics.issuedLine(token: "a1b2c3", entryID: 7, kind: .addon, url: remote, start: 12.5)
        expect(issued.hasPrefix("loadfile issued token=a1b2c3 entry=7 kind=addon url=<url:"),
               "the issued line names the token, entry and kind: \(issued)")
        expect(issued.hasSuffix(" start=12.500"), "the issued line names the requested start: \(issued)")
        expect(!issued.contains("cdn.example.test") && !issued.contains("secret") && !issued.contains("apikey") && !issued.contains("pass")
                   && !issued.contains("/dl/") && !issued.contains("8443"),
               "the issued line carries no path, query, credential or port")
        let fromStart = PlayerLoadDiagnostics.issuedLine(token: "a1b2c3", entryID: 8, kind: .loopback,
                                                         url: URL(string: "http://127.0.0.1:11470/h/0")!, start: nil)
        expect(fromStart.contains("kind=loopback url=") && fromStart.hasSuffix(" start=-"),
               "a load from the top prints start=-: \(fromStart)")

        // start-file and open stats.
        expect(PlayerLoadDiagnostics.startFileLine(token: "a1b2c3", entryID: 7, sinceLoadfileMs: 12)
                   == "start-file token=a1b2c3 entry=7 afterLoadfileMs=12",
               "the start-file line names the time since loadfile")
        expect(PlayerLoadDiagnostics.startFileLine(token: nil, entryID: 9, sinceLoadfileMs: nil)
                   == "start-file token=- entry=9 afterLoadfileMs=-",
               "an unattributed start-file prints dashes")
        expect(PlayerLoadDiagnostics.openStatsLine(token: "a1b2c3", fileFormat: "matroska,webm", openMs: 6700, byteSeeks: 3)
                   == "open stats token=a1b2c3 format=matroska,webm openMs=6700 byteSeeks=3",
               "open stats name the demuxer, the open time and the byte-level seeks")
        expect(PlayerLoadDiagnostics.openStatsLine(token: "a1b2c3", fileFormat: nil, openMs: nil, byteSeeks: nil)
                   == "open stats token=a1b2c3 format=- openMs=- byteSeeks=-",
               "missing open stats print dashes")
        expect(PlayerLoadDiagnostics.sanitizedFormat("mov,mp4 /x?token=1\n") == "mov,mp4xtoken1",
               "the demuxer name keeps only short plain characters")
        expect(PlayerLoadDiagnostics.sanitizedFormat(String(repeating: "a", count: 80)).count == 32,
               "the demuxer name is capped")
        expect(PlayerLoadDiagnostics.elapsedMs(fromNs: 1_000_000_000, toNs: 7_700_000_000) == 6700
                   && PlayerLoadDiagnostics.elapsedMs(fromNs: 5_000_000, toNs: 1_000_000) == 0,
               "elapsed milliseconds never go negative")

        // The handoff summary: one line from EOF to the next episode's first frame and audio.
        let lines = Lines()
        let clock = FakeClock()
        let recorder = BingeHandoffRecorder<String>(nowMs: { clock.now }, label: { $0 }, emit: { lines.append($0) })
        clock.set(1_000); recorder.armAtEOF()
        // The controller marks loadfile and START_FILE before the player binds the issued token.
        clock.set(1_200); recorder.mark(.loadfile, owner: "next")
        clock.set(1_250); recorder.mark(.startFile, owner: "next")
        clock.set(1_260); recorder.mark(.loaded, owner: "trailer")
        clock.set(1_300); recorder.bind(owner: "next")
        clock.set(7_900); recorder.mark(.loaded, owner: "next")
        clock.set(8_000); recorder.mark(.loaded, owner: "next")
        clock.set(8_100); recorder.mark(.frame, owner: "next")
        expect(lines.all.isEmpty, "no summary before the audio receipt")
        clock.set(8_400); recorder.mark(.audio, owner: "next")
        expect(lines.all == ["handoff token=next eof=+0ms loadfile=+200ms start=+250ms loaded=+6900ms frame=+7100ms audio=+7400ms prefetch=not-armed transport=addon"],
               "one summary with offsets from EOF, first write wins: \(lines.all)")
        clock.set(9_000); recorder.mark(.audio, owner: "next"); recorder.finish(owner: "next")
        expect(lines.all.count == 1, "the summary is written once")

        // A lane with no audio receipt writes a partial line at its deadline.
        let partial = Lines()
        let partialRecorder = BingeHandoffRecorder<String>(nowMs: { clock.now }, label: { $0 }, emit: { partial.append($0) })
        clock.set(10_000); partialRecorder.armAtEOF()
        clock.set(10_500); partialRecorder.bind(owner: "av")
        clock.set(12_000); partialRecorder.mark(.frame, owner: "av")
        partialRecorder.finish(owner: "other")
        expect(partial.all.isEmpty, "another owner cannot finish the handoff")
        partialRecorder.finish(owner: "av")
        expect(partial.all == ["handoff token=av eof=+0ms loadfile=+500ms start=- loaded=- frame=+2000ms audio=- prefetch=not-armed transport=addon"],
               "a bind without a loadfile mark uses the bind time and missing marks print dashes: \(partial.all)")

        // A retry of the advanced episode rebinds to the newer load and keeps the EOF anchor.
        let retry = Lines()
        let retryRecorder = BingeHandoffRecorder<String>(nowMs: { clock.now }, label: { $0 }, emit: { retry.append($0) })
        clock.set(20_000); retryRecorder.armAtEOF()
        clock.set(20_100); retryRecorder.mark(.loadfile, owner: "first")
        retryRecorder.bind(owner: "first")
        clock.set(20_200); retryRecorder.mark(.startFile, owner: "first")
        clock.set(23_000); retryRecorder.mark(.loadfile, owner: "second")
        retryRecorder.bind(owner: "second")
        clock.set(24_000); retryRecorder.mark(.frame, owner: "first")
        clock.set(24_500); retryRecorder.mark(.frame, owner: "second")
        clock.set(24_600); retryRecorder.mark(.audio, owner: "second")
        expect(retry.all == ["handoff token=second eof=+0ms loadfile=+3000ms start=- loaded=- frame=+4500ms audio=+4600ms prefetch=not-armed transport=addon"],
               "a rebind clears the older load's marks: \(retry.all)")

        // A load bound before its engine marks loadfile keeps the real loadfile time; the bind time is only a
        // stand-in for a lane that never marks one.
        let late = Lines()
        let lateRecorder = BingeHandoffRecorder<String>(nowMs: { clock.now }, label: { $0 }, emit: { late.append($0) })
        clock.set(50_000); lateRecorder.armAtEOF()
        clock.set(50_100); lateRecorder.bind(owner: "next")
        clock.set(50_400); lateRecorder.mark(.loadfile, owner: "next")
        clock.set(50_500); lateRecorder.mark(.startFile, owner: "next")
        clock.set(50_600); lateRecorder.mark(.loadfile, owner: "next")
        clock.set(51_000); lateRecorder.mark(.frame, owner: "next")
        clock.set(51_200); lateRecorder.mark(.audio, owner: "next")
        expect(late.all == ["handoff token=next eof=+0ms loadfile=+400ms start=+500ms loaded=- frame=+1000ms audio=+1200ms prefetch=not-armed transport=addon"],
               "an engine loadfile after the bind replaces the bind time once: \(late.all)")

        // Without an EOF arm, or after the arm went stale, nothing is written.
        let idle = Lines()
        let idleRecorder = BingeHandoffRecorder<String>(nowMs: { clock.now }, label: { $0 }, emit: { idle.append($0) })
        clock.set(30_000); idleRecorder.bind(owner: "manual")
        idleRecorder.mark(.frame, owner: "manual"); idleRecorder.mark(.audio, owner: "manual")
        idleRecorder.finish(owner: "manual")
        clock.set(40_000); idleRecorder.armAtEOF()
        clock.set(40_000 + BingeHandoffTimeline<String>.maxArmAgeMs + 1); idleRecorder.bind(owner: "late")
        idleRecorder.mark(.frame, owner: "late"); idleRecorder.mark(.audio, owner: "late")
        idleRecorder.finish(owner: "late")
        expect(idle.all.isEmpty, "a load not preceded by a fresh EOF writes no handoff line: \(idle.all)")

        print(failed == 0 ? "ALL PASS (\(passed) checks)" : "FAILED \(failed) of \(passed + failed) checks")
        if failed > 0 { exit(1) }
    }
}

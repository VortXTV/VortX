import AVFoundation
import Foundation

// Only a synthetic silent WAV. No test ever starts audio hardware.
private final class SilentPlayer: AVAudioPlayer {
    var starts = 0
    var stopped = false
    var canStart = true
    var point: Double = 0
    override func play() -> Bool { starts += 1; return canStart }
    override func stop() { stopped = true }
    override func pause() {}
    override var currentTime: TimeInterval {
        get { point }
        set { point = newValue }
    }
}

@main @MainActor enum MusicQueueTests {
    @MainActor private final class Admission { var allowed = true }
    private static var checks = 0
    private static func check(_ ok: @autoclosure () -> Bool, _ name: String) {
        precondition(ok(), name)
        checks += 1
    }
    private static func settle(_ queue: MusicQueue) async {
        for _ in 0..<1_000 where queue.loading { try? await Task.sleep(for: .milliseconds(1)) }
        check(!queue.loading, "bounded load")
    }
    private static func silence(tagged: Bool = false) -> Data {
        let samples = 16_000
        var bytes = Data()
        func word(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) } }
        bytes += Data("RIFF".utf8); word(UInt32(36 + samples + (tagged ? 42 : 0)))
        bytes += Data("WAVEfmt ".utf8); word(16); word(65_537); word(8_000); word(16_000); word(1_048_578)
        if tagged {
            bytes += Data("LIST".utf8); word(34); bytes += Data("INFOINAM".utf8); word(8)
            bytes += Data("Silence\0IART".utf8); word(5); bytes += Data("Test\0\0".utf8)
        }
        bytes += Data("data".utf8); word(UInt32(samples)); bytes += Data(count: samples)
        return bytes
    }
    static func main() async throws {
        let bytes = silence()
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Silent Clip.wav")
        try bytes.write(to: file)
        let first = MusicTrack.picked(file)!
        let tagged = silence(tagged: true)
        let second = MusicTrack(name: "Second") { tagged }
        let broken = MusicTrack(name: "Broken") { Data() }
        check(MusicTrack.picked(URL(string: "https://invalid.example/test.mp3")!) == nil, "remote input refused")
        check(MusicTrack.picked(URL(string: "file://host/file.wav")!) == nil, "host refused")
        check(MusicTrack.picked(file.appendingPathExtension("m3u8")) == nil, "playlist refused")
        let link = file.deletingLastPathComponent().appendingPathComponent("link.wav")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let linked = try? await MusicTrack.picked(link)!.load()
        check(linked == nil, "link refused")
        let copy = try await first.load()
        check(copy == bytes, "selected local bytes only")
        let admission = Admission()
        var made: [SilentPlayer] = []
        let queue = MusicQueue(allowed: { admission.allowed }) { data in
            let player = try SilentPlayer(data: data)
            made.append(player)
            return player
        }
        queue.add(Array(repeating: second, count: 101), ticket: queue.ticket)
        check(queue.tracks.isEmpty && queue.issue != nil, "queue capacity")
        queue.add([second, second], ticket: queue.ticket)
        check(queue.tracks.count == 1, "a repeated callback cannot duplicate row identity")
        queue.clear()
        let original = queue.ticket
        queue.add([first, second, broken], ticket: original)
        check(queue.tracks.count == 3 && !queue.playing && !queue.loading && made.isEmpty, "add does not play")
        queue.search = "cLÍp"
        check(queue.matches.map(\.id) == [first.id], "queue search")
        queue.toggle()
        await settle(queue)
        check(made.count == 1 && made[0].starts == 1 && queue.playing && queue.duration == 1, "explicit start")
        queue.seek(0.75)
        check(queue.position == 0.75 && made[0].point == 0.75, "seek")
        queue.seek(.nan)
        check(queue.position == 0.75, "nonfinite seek refused")
        queue.toggle()
        check(!queue.playing, "pause")
        queue.audioPlayerDidFinishPlaying(made[0], successfully: true)
        check(queue.index == 0 && !queue.loading, "paused completion cannot advance")
        queue.toggle()
        check(made[0].starts == 2, "resume same audio")
        queue.audioPlayerDidFinishPlaying(made[0], successfully: true)
        await settle(queue)
        check(queue.index == 1 && made[0].stopped && made.count == 2, "one successful advance")
        check(queue.tracks[1].label == "Silence · Test" && queue.tracks[0].label == "Silent Clip.wav", "tags and fallback")
        queue.audioPlayerDidFinishPlaying(made[0], successfully: false)
        check(queue.playing && queue.index == 1 && queue.issue == nil, "stale callback")
        queue.move(-1)
        await settle(queue)
        check(queue.index == 0 && made[1].stopped, "previous")
        queue.move(1)
        await settle(queue)
        queue.remove(first.id)
        check(queue.index == 0 && queue.playing && queue.tracks[0].id == second.id, "remove prior")
        queue.audioPlayerDecodeErrorDidOccur(made.last!, error: nil)
        check(!queue.playing && queue.issue != nil && queue.index == 0, "no skip on failure")
        queue.play(broken.id)
        await settle(queue)
        check(!queue.playing && !queue.loading && queue.issue != nil, "invalid file stops")
        queue.remove(broken.id)
        check(queue.index == 0 && !queue.playing, "remove current never starts next")
        queue.toggle()
        await settle(queue)
        queue.audioPlayerDidFinishPlaying(made.last!, successfully: true)
        check(!queue.playing && !queue.loading && queue.issue == nil, "end never wraps")
        queue.clear()
        queue.add([first], ticket: original)
        check(queue.search.isEmpty && queue.tracks.isEmpty && queue.issue == nil && !queue.accepts(original), "stale picker")
        let slow = MusicTrack(name: "Late") { try? await Task.sleep(for: .milliseconds(30)); return bytes }
        queue.add([slow, second], ticket: queue.ticket)
        let before = made.count
        queue.play(slow.id)
        await Task.yield()
        queue.play(second.id)
        await settle(queue)
        try await Task.sleep(for: .milliseconds(45))
        check(made.count == before + 1 && queue.index == 1, "late loader cannot win")
        admission.allowed = false
        queue.tick()
        check(queue.tracks.isEmpty && made.last!.stopped && !queue.playing, "owner loss revokes audio and queue")
        queue.add([second], ticket: queue.ticket)
        check(queue.tracks.isEmpty, "ineligible picker")
        admission.allowed = true
        queue.add([slow], ticket: queue.ticket)
        queue.toggle()
        queue.clear()
        try await Task.sleep(for: .milliseconds(45))
        check(made.count == before + 1 && queue.tracks.isEmpty && !queue.playing, "unmount cancels")
        queue.add([first], ticket: queue.ticket)
        queue.toggle()
        await settle(queue)
        queue.toggle()
        made.last!.canStart = false
        queue.toggle()
        check(!queue.playing && queue.issue != nil, "resume failure surfaced")
        queue.toggle()
        await settle(queue)
        let interrupted = queue.ticket
        queue.setActive(false)
        check(!queue.accepts(queue.ticket) && queue.tracks.isEmpty && made.last!.stopped, "inactive room cannot admit")
        queue.setActive(true)
        check(!queue.accepts(interrupted) && queue.accepts(queue.ticket) && !queue.playing, "reactivation is empty")
        print("MusicQueueTests passed: \(checks) checks")
    }
}

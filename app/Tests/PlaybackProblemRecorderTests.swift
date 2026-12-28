import Foundation

@MainActor private var failed = 0

@MainActor
private func check(_ condition: @autoclosure () -> Bool, _ name: String) {
    let passed = condition()
    if !passed { failed += 1 }
    print("\(passed ? "PASS" : "FAIL")  \(name)")
}

@main @MainActor private enum PlaybackProblemRecorderTests {
    static func main() {
        typealias Recorder = PlaybackProblemRecorder<Int>
        let recorder = Recorder()
        var allowed = true
        var mount: Int? = nil
        var position: Double? = nil
        var state = PlaybackProblemState.starting
        var reads = 0
        func send(_ action: PlaybackProblemAction, _ second: Double) {
            recorder.accept(action, at: second) {
                reads += 1
                guard allowed else { return nil }
                return .init(mount: mount, state: state, route: mount == nil ? .unknown : .system,
                             position: position)
            }
        }

        send(.tick, 100); send(.mark, 100); send(.edge, 100); send(.seek, 100)
        check(reads == 0 && recorder.rows.isEmpty, "idle player never samples")
        allowed = false
        send(.start, 100)
        check(recorder.phase == .idle && recorder.rows.isEmpty, "refuse start without a current adult viewer")
        allowed = true
        send(.start, 100)
        check(recorder.phase == .recording && recorder.rows.first?.state == .starting, "start during loading")
        send(.mark, 100.25)
        mount = 1; position = 15; state = .playing
        send(.edge, 101)
        check(recorder.rows.last?.event == .started && recorder.rows.last?.offsetMS == 1000,
              "startup ends at a real playback transition")
        position = 16
        send(.tick, 102); send(.tick, 103)
        state = .paused
        for second in 104...112 { send(.tick, Double(second)) }
        check(!recorder.rows.contains(where: { $0.state == .stalled }), "pause never counts as a stall")
        state = .playing
        send(.tick, 113); send(.tick, 114); send(.seek, 114.5)
        position = 250
        send(.tick, 115); send(.tick, 116)
        check(recorder.rows.contains(where: { $0.state == .seeking }) && recorder.rows.last?.state == .playing,
              "seek resets the old progress baseline")
        for second in 117...121 { send(.tick, Double(second)) }
        check(recorder.rows.last?.state == .stalled, "detect a stationary settled playhead")
        send(.mark, 121.25)
        check(recorder.markCount == 2 && recorder.rows.last?.offsetMS == 21250, "multiple monotonic marks")
        position = 251
        send(.tick, 122)
        check(recorder.rows.last?.event == .resumed, "progress after a stall records recovery")
        state = .buffering
        send(.edge, 122.2)
        state = .recovering
        send(.edge, 122.4)
        state = .failed
        send(.edge, 122.5)
        check(recorder.rows.suffix(3).map(\.state) == [.buffering, .recovering, .failed], "retain fast recovery edges")
        state = .playing; mount = 2
        send(.tick, 123)
        check(recorder.rows.last?.event == .replacement && recorder.rows.last?.positionMS == nil,
              "a replacement drops stale position and resets the stall clock")
        send(.tick, 124)
        check(recorder.rows.last?.state == .playing, "replacement does not inherit a stall")
        let count = recorder.rows.count
        send(.tick, 120); send(.tick, .nan); send(.tick, .infinity); send(.start, 130)
        check(recorder.rows.count == count, "late callbacks, invalid clocks and duplicate starts are inert")
        for value in [Double.nan, .infinity, -.infinity, -1, .greatestFiniteMagnitude, 1_700_000_000] {
            position = value
            send(.mark, 125)
            check(recorder.rows.last?.positionMS == nil, "reject invalid position \(value)")
        }
        send(.stop, 126)
        let frozen = recorder.rows
        send(.tick, 130); send(.mark, 131); send(.start, 132)
        check(recorder.phase == .review && recorder.rows == frozen, "review is frozen until deliberate discard")
        recorder.discard()
        check(recorder.phase == .idle && recorder.rows.isEmpty && recorder.markCount == 0,
              "discard erases readings and marks")
        send(.start, 150); send(.mark, 151)
        allowed = false
        send(.tick, 152)
        check(recorder.phase == .idle && recorder.rows.isEmpty, "revoking access destroys the recording")
        allowed = true
        position = 4
        send(.start, 160)
        state = .buffering
        send(.edge, 161)
        state = .playing
        send(.tick, 162)
        check(recorder.rows.last?.event != .resumed, "clearing a spinner alone does not prove recovery")
        position = 5
        send(.tick, 163)
        check(recorder.rows.last?.event == .resumed, "settled progress confirms recovery after buffering")
        send(.tick, 173)
        check(recorder.rows.last?.state == .playing, "a sampling gap is not a stationary-playhead observation")
        recorder.discard()
        send(.start, 200)
        for _ in 0..<100 { send(.mark, 201) }
        check(recorder.markCount == Recorder.markLimit && recorder.rows.count == Recorder.markLimit + 1,
              "bookmark spam is bounded independently of sampling")
        position = 12345
        send(.mark, 2000.5)
        check(recorder.rows.last?.positionMS == nil, "a late wakeup cannot attribute a later position to the deadline")
        check(recorder.phase == .review && recorder.elapsedMS == 1_800_000 && recorder.rows.last?.event == .stop,
              "auto-stop at 30 minutes even if the timer wakes late")
        recorder.discard()
        send(.start, 5000)
        for i in 1...10_000 {
            state = i.isMultiple(of: 2) ? .buffering : .playing
            send(.edge, 5000 + Double(i) / 100)
        }
        check(recorder.rows.count <= Recorder.rowLimit && recorder.phase == .review,
              "edge storms cannot exhaust memory")
        if failed > 0 { exit(1) }
    }
}

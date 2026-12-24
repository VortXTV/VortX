@main
enum RealtimeReconnectTests {
    static func main() async {
        var backoff = RealtimeReconnectBackoff()
        let high = Double(1).nextDown
        let samples: [(Double, UInt64)] = [
            (0.5, 1_125), (0, 1_500), (high, 5_000), (0.25, 7_000), (0.75, 18_000),
            (0, 22_500), (high, 30_000), (0.5, 26_250),
        ]
        for (sample, expected) in samples {
            let delay = backoff.nextMilliseconds(random: { sample })
            precondition(delay == expected)
            let ready = await RealtimeReconnectBackoff.wait(milliseconds: delay) { nanos in
                precondition(nanos == expected * 1_000_000)
            }
            precondition(ready)
        }
        backoff.reset()
        precondition(backoff.nextMilliseconds(random: { high }) == 1_250)
        backoff.reset()
        precondition(backoff.nextMilliseconds(random: { 0 }) == 1_000)
        let interrupted = await RealtimeReconnectBackoff.wait(milliseconds: 1_000) { _ in
            throw CancellationError()
        }
        precondition(!interrupted)
        let cancelled = await Task {
            await RealtimeReconnectBackoff.wait(milliseconds: 1_000) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }.value
        precondition(!cancelled)
        print("PASS realtime reconnect jitter, cap, reset and cancellation")
    }
}

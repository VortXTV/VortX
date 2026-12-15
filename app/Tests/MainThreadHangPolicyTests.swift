import Foundation

// Compiled with the production MainThreadHangPolicy.swift only. Run-loop activities are replayed
// with synthetic uptime stamps, so no run loop, observer or log file is involved.
@main
struct MainThreadHangPolicyTests {
    typealias Policy = MainThreadHangPolicy
    static func ms(_ value: Double) -> UInt64 { UInt64(value * 1_000_000) }

    static func main() {
        sleepIsNeverAStall()
        eachPhaseIsAttributed()
        thresholdIsInclusiveAt100ms()
        logsAreRateLimitedWithASummary()
        nonMonotonicStampsAreIgnored()
        remotePressAttribution()
        print("PASS main-thread stalls: sleep excluded, phase attributed, 100 ms threshold, rate-limited summary")
    }

    static func remotePressAttribution() {
        var input = Policy.RemoteInput()
        precondition(input.observe(pressed: 0, received: 1, finished: 1.2) == nil)
        precondition(input.observe(pressed: 1, received: 0.8, finished: 1.2) == nil)
        precondition(input.observe(pressed: 1, received: 1.3, finished: 1.2) == nil)
        precondition(input.observe(pressed: 1, received: 1.2, finished: .infinity) == nil)
        precondition(input.observe(pressed: .nan, received: 1.2, finished: 1.3) == nil)
        precondition(input.observe(pressed: 1, received: 1.04, finished: 1.099) == nil)
        precondition(input.observe(pressed: 1, received: 1.125, finished: 1.129)
                     == "remote input deliveryMs=125 handlerMs=4")
        precondition(input.observe(pressed: 2, received: 2.4, finished: 2.5) == nil)
        precondition(input.observe(pressed: 12, received: 12.003, finished: 12.15)
                     == "remote input deliveryMs=3 handlerMs=147")
    }

    static func sleepIsNeverAStall() {
        var policy = Policy()
        var now: UInt64 = 1_000_000_000
        for _ in 0..<50 {
            precondition(policy.observe(.entry, at: now) == nil)
            now += ms(2); precondition(policy.observe(.sources, at: now) == nil)
            now += ms(5); precondition(policy.observe(.commitStart, at: now) == nil)
            now += ms(3); precondition(policy.observe(.sleep, at: now) == nil)
            now += ms(5_000)   // idle in mach_msg: not main-thread work
            precondition(policy.observe(.wake, at: now) == nil)
            now += ms(4); precondition(policy.observe(.exit, at: now) == nil)
            now += ms(1)
        }
    }

    static func eachPhaseIsAttributed() {
        let cases: [(Policy.Activity, Policy.Phase)] = [
            (.wake, .wake), (.sources, .sources), (.commitStart, .commit), (.exit, .event), (.entry, .loop),
        ]
        for (start, phase) in cases {
            var policy = Policy()
            _ = policy.observe(start, at: ms(1_000))
            let stall = policy.observe(.sleep, at: ms(1_250))
            precondition(stall == Policy.Stall(milliseconds: 250, phase: phase, suppressed: 0, worstSuppressedMilliseconds: 0),
                         "\(phase) was misattributed: \(String(describing: stall))")
            precondition(Policy.reason(for: stall!, playerActive: true).hasPrefix("main thread stalled 250 ms in \(phase.rawValue)"))
        }
    }

    static func thresholdIsInclusiveAt100ms() {
        var policy = Policy()
        _ = policy.observe(.wake, at: ms(10_000))
        precondition(policy.observe(.sources, at: ms(10_099)) == nil)
        precondition(policy.observe(.sleep, at: ms(10_199))?.milliseconds == 100)
        precondition(Policy.threshold == 0.1)
    }

    static func logsAreRateLimitedWithASummary() {
        var policy = Policy()
        _ = policy.observe(.wake, at: ms(0))
        precondition(policy.observe(.sleep, at: ms(300)) != nil)
        // Two more stalls inside the quiet interval are counted, not logged.
        _ = policy.observe(.wake, at: ms(1_000))
        precondition(policy.observe(.sleep, at: ms(1_400)) == nil)
        _ = policy.observe(.wake, at: ms(2_000))
        precondition(policy.observe(.sleep, at: ms(2_150)) == nil)
        // The next one after the interval carries the summary of what was held back.
        _ = policy.observe(.exit, at: ms(Policy.minimumLogInterval * 1_000 + 500))
        let stall = policy.observe(.entry, at: ms(Policy.minimumLogInterval * 1_000 + 620))
        precondition(stall == Policy.Stall(milliseconds: 120, phase: .event, suppressed: 2, worstSuppressedMilliseconds: 400))
        let reason = Policy.reason(for: stall!, playerActive: false)
        precondition(reason == "main thread stalled 120 ms in event player=off (+2 more, worst 400 ms)", reason)
        // The summary resets once it has been reported.
        _ = policy.observe(.sleep, at: ms(Policy.minimumLogInterval * 1_000 + 630))
        _ = policy.observe(.wake, at: ms(Policy.minimumLogInterval * 3_000))
        precondition(policy.observe(.sleep, at: ms(Policy.minimumLogInterval * 3_000 + 200))?.suppressed == 0)
    }

    static func nonMonotonicStampsAreIgnored() {
        var policy = Policy()
        _ = policy.observe(.wake, at: ms(5_000))
        precondition(policy.observe(.sleep, at: ms(4_000)) == nil)
    }
}

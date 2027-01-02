import Foundation

// EXTRACTED_MODELS
// EXTRACTED_RECOVERY

private final class DispatchQueue {
    static let main = DispatchQueue()
    var work: [() -> Void] = []
    func async(execute: @escaping () -> Void) { work.append(execute) }
    func drain() {
        let pending = work
        work = []
        pending.forEach { $0() }
    }
}
private final class Delegate {
    var events: [PlayerTimePositionEvent] = []
    func propertyChange(propertyName: String, data: Any?, loadToken: PlayerLoadToken) {
        if let event = data as? PlayerTimePositionEvent { events.append(event) }
    }
}
private struct Prefetch {
    var keptOpenOwner: PlayerLoadToken?
    func keepsOpen(owner: PlayerLoadToken) -> Bool { keptOpenOwner == owner }
}
private final class NativeClock {
    var lastTimePosEmit: TimeInterval = 0
    var initialPosition = MPVInitialPositionGate<PlayerLoadToken>()
    var seekSettlement = MPVSeekSettlementPolicy<PlayerLoadToken>()
    func update<T>(_ body: (NativeClock) -> T) -> T { body(self) }
}
private final class Controller {
    var mpv: Int? = 1
    var activeLoadToken: PlayerLoadToken? = PlayerLoadToken()
    let loadTokenLock = NSLock()
    let native = NativeClock()
    var seekSettlement: MPVSeekSettlementPolicy<PlayerLoadToken> {
        get { native.seekSettlement }
        set { native.seekSettlement = newValue }
    }
    var paused: Bool? = false, buffering: Bool? = false
    var flagReads = 0
    var seekOnPauseRead = false
    func diagnosticFlag(_ name: String, handle: OpaquePointer) -> Bool? {
        flagReads += 1
        if seekOnPauseRead { seekOnPauseRead = false; issue(seeking: false) }
        return name == MPVProperty.pause ? paused : buffering
    }
    func beginOpening() { native.initialPosition.begin(owner: activeLoadToken) }
    func sample(_ seconds: Double, at time: Double, interval: Double = 0.25,
                seeking: Bool? = false, eof: Bool? = false) -> Bool {
        let owner = activeLoadToken!
        let evidence = seekSettlement.evidence(owner: owner, seeking: seeking, eofReached: eof)
        guard shouldEmitPosition(owner: owner, seconds: seconds, evidence: evidence, now: time,
                                 minInterval: interval, handle: OpaquePointer(bitPattern: 1)!) else { return false }
        emit("time-pos", PlayerTimePositionEvent(seconds: seconds, loadToken: owner, mpvSeekSettlement: evidence),
             loadToken: owner)
        return true
    }
    var seekEOFRecovery = SeekEOFRecoveryPolicy<PlayerLoadToken>(), seekEOFTerminalPark = SeekEOFTerminalParkPolicy<PlayerLoadToken>()
    var startMuted = false, loopPlayback = false
    var previewSeekStorm = MPVPreviewSeekStormPolicy<PlayerLoadToken>()
    var bingePrefetch = Prefetch()
    func getDouble(_ name: String) -> Double { name == MPVProperty.duration ? 100 : 0 }
    var playDelegate: Delegate? = Delegate()
    init() { seekSettlement.reset(owner: activeLoadToken) }
    func callbackLoadToken() -> PlayerLoadToken? { activeLoadToken }
    func issue(seeking: Bool, accepted: Bool = true) {
        let lease = seekSettlement.beginIssue(owner: activeLoadToken!, seeking: seeking)!
        seekSettlement.completeIssue(lease, accepted: accepted)
    }
    func nativeSeek() { seekSettlement.observeSeek(owner: activeLoadToken!) }
    func nativeRestart(seeking: Bool? = false, eof: Bool? = false) {
        seekSettlement.observeRestart(owner: activeLoadToken!, seeking: seeking, eofReached: eof)
    }
    func queuePosition(_ seconds: Double, seeking: Bool? = false, eof: Bool? = false) {
        let owner = activeLoadToken!
        let evidence = seekSettlement.evidence(owner: owner, seeking: seeking, eofReached: eof)
        emit("time-pos", PlayerTimePositionEvent(seconds: seconds, loadToken: owner, mpvSeekSettlement: evidence),
             loadToken: owner)
    }
    func strictAuthority(_ evidence: MPVSeekSettlementEvidence) -> Bool {
        acceptsCurrentSeekEvent(evidence, owner: activeLoadToken!)
            || acceptsSettledPosition(evidence, owner: activeLoadToken!)
    }
    func replaceSource() {
        activeLoadToken = PlayerLoadToken()
        seekSettlement.reset(owner: activeLoadToken)
    }
    var last: PlayerTimePositionEvent? { playDelegate?.events.last }

    // EXTRACTED_CONTROLLER_METHODS
}

@main private enum MPVPositionAuthorityControllerTests {
    static var failures: [String] = []
    static func check(_ value: @autoclosure () -> Bool, _ message: String) {
        if !value() { failures.append(message) }
    }
    static func fresh(_ action: (Controller) -> Void) {
        DispatchQueue.main.work = []
        action(Controller())
        DispatchQueue.main.work = []
    }
    static func main() {
        for interval in [0.25, 0.5] {
            // A 25 fps opening, including mpv's zero sample. The unarmed controller
            // exercises the original cadence through the very same production method.
            func firstPositive(armed: Bool) -> Int? {
                let c = Controller()
                if armed { c.beginOpening() }
                var first: Int?
                for ms in stride(from: 0, through: 1_000, by: 40) {
                    let t = Double(ms) / 1_000
                    _ = c.sample(t, at: 1 + t, interval: interval)
                    DispatchQueue.main.drain()
                    if first == nil, let value = c.last, value.transportSettled, value.seconds > 0 { first = ms }
                }
                check(c.flagReads == (armed ? 2 : 0), "pause flags are checked only for the opening exception")
                return first
            }
            let baseline = firstPositive(armed: false), opening = firstPositive(armed: true)
            check(baseline == (interval == 0.25 ? 280 : 520) && opening == 40, "first settled clock beats the scrubber")
            print("Synthetic 25 fps clock, interval \(interval)s: \(baseline ?? -1) ms -> \(opening ?? -1) ms")
        }
        fresh { c in
            c.beginOpening()
            check(c.sample(0, at: 1), "initial zero is still forwarded")
            check(!c.sample(0.02, at: 1.02, seeking: true) && !c.sample(0.02, at: 1.03),
                  "an unsettled positive and a replay of that position stay throttled")
            check(!c.sample(0.03, at: 1.04, eof: nil) && !c.sample(0.04, at: 1.05, eof: true),
                  "missing or positive EOF never authorizes a bypass")
            check(c.sample(0.05, at: 1.06) && !c.sample(0.06, at: 1.07), "one advancing opening sample")
            c.replaceSource(); c.beginOpening()
            check(c.sample(0.01, at: 1.08), "a replacement has a fresh allowance inside the prior interval")
            c.issue(seeking: false)
            DispatchQueue.main.drain()
            check(c.playDelegate?.events.count == 1 && c.last?.transportSettled == false,
                  "old queued owner is rejected and intervening seek downgrades new evidence")
        }
        for (paused, buffering) in [(true, false), (false, true), (nil, false), (false, nil)] as [(Bool?, Bool?)] {
            fresh { c in
                c.beginOpening(); _ = c.sample(0, at: 1)
                c.paused = paused; c.buffering = buffering
                check(!c.sample(0.04, at: 1.04), "paused, buffering or unknown playback is not accelerated")
                check(c.sample(0.28, at: 1.28), "pause uncertainty preserves ordinary cadence")
            }
        }
        fresh { c in
            c.beginOpening(); _ = c.sample(0, at: 1)
            c.seekOnPauseRead = true
            check(!c.sample(0.04, at: 1.04), "a seek between dequeue and native pause checks retires the exception")
            c.nativeSeek(); c.nativeRestart()
            check(!c.sample(0.08, at: 1.08), "a settled seek is not an opening")
        }
        fresh { c in
            c.beginOpening(); _ = c.sample(0, at: 1)
            c.nativeSeek(); c.nativeRestart()
            check(!c.sample(0.04, at: 1.04) && c.flagReads == 0, "a native seek cannot acquire an unused opening")
        }
        fresh { c in
            c.beginOpening()
            check(c.sample(0.04, at: 1) && !c.sample(0.08, at: 1.04) && c.flagReads == 0,
                  "an ordinary positive publication consumes the opening without extra reads")
        }
        // Policy admission is command-type agnostic: every relative or absolute call uses beginIssue.
        for commands in [["relative", "relative"], ["relative", "relative", "relative", "relative", "relative"],
                         ["absolute", "relative", "absolute", "relative"]] {
            fresh { c in
                for index in commands.indices { c.issue(seeking: index > 0) }
                c.nativeSeek(); c.nativeRestart()
                c.queuePosition(321.25)
                DispatchQueue.main.drain()
                check(c.last?.seconds == 321.25 && c.last?.positionSettled == true,
                      "\(commands.joined(separator: "+")): native settled position survives actual emit")
                check(c.last?.transportSettled == false && c.last?.mpvSeekSettlement?.attributed == false,
                      "ambiguous physical landing must not invent command attribution")
                check(c.last.map { !c.strictAuthority($0.mpvSeekSettlement!) } == true,
                      "resume/start/EOF/recovery admission remains attribution-gated")
            }
        }
        fresh { c in
            c.issue(seeking: false); c.issue(seeking: true)
            c.nativeSeek(); c.nativeRestart()
            c.queuePosition(50)
            c.issue(seeking: false) // Main delivery arrives after the newer accepted command.
            DispatchQueue.main.drain()
            check(c.last?.positionSettled == false && c.last?.transportSettled == false,
                  "queued older-generation position loses authority after a new seek")
            c.nativeRestart() // A stale restart cannot settle a command before its SEEK boundary.
            c.queuePosition(100)
            DispatchQueue.main.drain()
            check(c.last?.positionSettled == false, "old restart before latest SEEK cannot prove a position")
            c.nativeSeek(); c.nativeRestart(); c.queuePosition(100)
            DispatchQueue.main.drain()
            check(c.last?.positionSettled == true && c.last?.transportSettled == true,
                  "a subsequent unambiguous native landing keeps full authority")
        }
        fresh { c in
            c.issue(seeking: false); c.issue(seeking: true)
            c.nativeSeek(); c.nativeRestart(); c.queuePosition(40)
            c.issue(seeking: false, accepted: false)
            DispatchQueue.main.drain()
            check(c.last?.positionSettled == true && c.last?.transportSettled == false,
                  "rejected newer command preserves the accepted physical landing")
        }
        fresh { c in
            c.issue(seeking: false); c.issue(seeking: true)
            c.nativeSeek(); c.nativeRestart(); c.queuePosition(40)
            c.nativeSeek() // Native refresh changes transport generation without a new app command.
            DispatchQueue.main.drain()
            check(c.last?.positionSettled == false, "native refresh retires a queued older physical position")
            c.queuePosition(42); DispatchQueue.main.drain()
            check(c.last?.positionSettled == false, "latest native SEEK still needs its non-EOF restart")
            c.nativeRestart(); c.queuePosition(42); DispatchQueue.main.drain()
            check(c.last?.positionSettled == true && c.last?.transportSettled == false,
                  "latest native restart restores physical position without inventing attribution")
        }
        fresh { c in
            c.issue(seeking: false); c.issue(seeking: true)
            c.nativeSeek(); c.nativeRestart(); c.queuePosition(40)
            c.replaceSource(); DispatchQueue.main.drain()
            check(c.playDelegate?.events.isEmpty == true, "source replacement rejects old queued position")
        }
        fresh { c in
            c.issue(seeking: false); c.issue(seeking: true)
            c.nativeSeek(); c.nativeRestart(); c.queuePosition(40)
            c.mpv = nil; DispatchQueue.main.drain()
            check(c.playDelegate?.events.isEmpty == true, "stop rejects queued position")
        }
        fresh { c in
            c.issue(seeking: false); c.issue(seeking: true)
            c.nativeSeek(); c.nativeRestart()
            // Paused/audio-only native restart can prove the same parked position without clock advance.
            for _ in 0..<3 { c.queuePosition(40); DispatchQueue.main.drain() }
            check(c.playDelegate?.events.allSatisfy { $0.positionSettled && !$0.transportSettled } == true,
                  "paused physical samples need no advancing clock or attribution")
        }
        for state: (Bool?, Bool?) in [(true, false), (nil, false), (false, true), (false, nil)] {
            fresh { c in
                c.issue(seeking: false); c.issue(seeking: true)
                c.nativeSeek(); c.nativeRestart(seeking: state.0, eof: state.1)
                c.queuePosition(321.25, seeking: state.0, eof: state.1)
                DispatchQueue.main.drain()
                check(c.last?.positionSettled == false && c.last?.transportSettled == false,
                      "seeking/EOF/unknown native state cannot prove target-shaped timestamps")
            }
        }
        fresh { c in
            c.bingePrefetch.keptOpenOwner = c.activeLoadToken
            c.nativeSeek(); c.queuePosition(80)
            c.nativeRestart(); c.queuePosition(99.5); c.queuePosition(99.49)
            DispatchQueue.main.drain()
            check(c.playDelegate?.events.map(\.seconds) == [99.49],
                  "a kept-open native seek drops unsettled positions and the final half second")
            c.issue(seeking: false); c.nativeSeek(); c.nativeRestart()
            c.queuePosition(99.5); DispatchQueue.main.drain()
            check(c.last?.seconds == 99.5 && c.last?.transportSettled == true,
                  "an accepted viewer seek into the final half second still reaches the delegate")
        }
        if failures.isEmpty { print("PASS: production MPV emit position authority and strict attribution regressions") }
        else { failures.forEach { print("FAIL: \($0)") }; exit(1) }
    }
}

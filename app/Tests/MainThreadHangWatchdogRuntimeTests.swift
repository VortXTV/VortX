import Foundation

// Runtime check of the production observer wiring on a real main run loop. Only the log sink and the
// player gate are fixtures; MainThreadHangWatchdog.swift and MainThreadHangPolicy.swift are production.
// Each mode runs in its own process so the rate limit of one cannot hide the other's line.
enum DiagnosticsLog {
    nonisolated(unsafe) static var lines: [String] = []
    static func log(_ category: String, _ message: String) { lines.append("[\(category)] \(message)") }
}

@MainActor
final class FullscreenPlaybackGate {
    static let shared = FullscreenPlaybackGate()
    var playerActive = true
}

@main
struct MainThreadHangWatchdogRuntimeTests {
    static let prefix = "[hang] main thread stalled "

    static func milliseconds(_ line: String) -> Int {
        guard line.hasPrefix(prefix) else { return -1 }
        return Int(line.dropFirst(prefix.count).prefix { $0.isNumber }) ?? -1
    }

    @MainActor static func main() {
        MainThreadHangWatchdog.install()
        MainThreadHangWatchdog.install()   // idempotent: one pair of observers
        switch CommandLine.arguments.dropFirst().first {
        case "idle":
            // Half-second sleeps between light timer wakes. Counting sleep would log ~500 ms lines; a busy
            // CI host may still preempt the thread briefly, which is real and stays under the bound.
            let idle = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in }
            RunLoop.main.run(until: Date().addingTimeInterval(1.6))
            idle.invalidate()
            precondition(DiagnosticsLog.lines.allSatisfy { (0..<300).contains(milliseconds($0)) }, "sleep was counted: \(DiagnosticsLog.lines)")
            print("PASS real run loop: kernel sleep between wakes is never reported (\(DiagnosticsLog.lines.count) short lines)")
        case "blocked":
            DispatchQueue.main.async { Thread.sleep(forTimeInterval: 0.25) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.7))
            let line = DiagnosticsLog.lines.first { milliseconds($0) >= 240 }
            precondition(line?.contains(" player=on") == true, "blocked main queue not reported: \(DiagnosticsLog.lines)")
            print("PASS real run loop: a blocked main queue is reported: \(line!)")
        default:
            preconditionFailure("usage: idle | blocked")
        }
    }
}

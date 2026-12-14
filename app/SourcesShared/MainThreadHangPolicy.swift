import Foundation

/// Accounting for main-thread stalls, driven by run-loop activity stamps (see MainThreadHangWatchdog).
/// Each activity closes the segment of main-thread work that the previous one opened. The interval
/// between the last before-waiting observer and the wake is the thread sleeping in the kernel, which is
/// never counted. Pure and clock-free, so the segmentation and rate limit are testable without a run loop.
struct MainThreadHangPolicy {
    /// A frame is 8-17 ms; 100 ms is a hitch a viewer sees (a frozen picture, a skipped animation).
    static let threshold: TimeInterval = 0.1
    /// One line per interval at most. A sustained stall storm would otherwise flood the 512 KiB log.
    static let minimumLogInterval: TimeInterval = 10

    /// Distinguish time spent waiting for UIKit to deliver a remote press
    /// from work in the synchronous handler. No key, title or absolute time
    /// leaves the catcher. This does not measure the subsequent frame.
    struct RemoteInput {
        private var lastReport: TimeInterval?

        mutating func observe(pressed: TimeInterval, received: TimeInterval, finished: TimeInterval) -> String? {
            guard pressed > 0, received >= pressed, finished >= received,
                  finished - pressed >= threshold, finished - pressed < 60,
                  lastReport.map({ finished - $0 >= minimumLogInterval }) ?? true else { return nil }
            lastReport = finished
            let delivery = Int(((received - pressed) * 1_000).rounded())
            let handler = Int(((finished - received) * 1_000).rounded())
            return "remote input deliveryMs=\(delivery) handlerMs=\(handler)"
        }
    }

    /// Run-loop activities, as the watchdog's observers see them.
    enum Activity: Sendable {
        case entry, sources, commitStart, sleep, wake, exit
    }

    /// Where the slow work ran. A short hint for the log, not a stack.
    enum Phase: String, Sendable {
        /// Outside the run loop: AppKit/UIKit event dispatch between one run-loop pass and the next.
        case event
        /// Input sources, run-loop blocks and main-queue work found without sleeping.
        case sources
        /// Woken by a timer, the main queue (main-actor tasks) or a port.
        case wake
        /// SwiftUI and Core Animation committing the frame before the thread sleeps.
        case commit
        /// Run-loop bookkeeping between activities.
        case loop
    }

    struct Stall: Equatable, Sendable {
        let milliseconds: Int
        let phase: Phase
        /// Stalls held back by the rate limit since the previous line, and the worst of them.
        let suppressed: Int
        let worstSuppressedMilliseconds: Int
    }

    private var segmentStart: UInt64?
    private var segmentPhase = Phase.loop
    private var lastReport: UInt64?
    private var suppressed = 0
    private var worstSuppressed = 0

    /// Record one activity at `now` (monotonic uptime nanoseconds). Returns a stall to log, if any.
    mutating func observe(_ activity: Activity, at now: UInt64) -> Stall? {
        let closed = segmentStart.flatMap { start in now >= start ? now - start : nil }
        let phase = segmentPhase
        switch activity {
        case .sleep: segmentStart = nil
        case .entry: segmentStart = now; segmentPhase = .loop
        case .sources: segmentStart = now; segmentPhase = .sources
        case .commitStart: segmentStart = now; segmentPhase = .commit
        case .wake: segmentStart = now; segmentPhase = .wake
        case .exit: segmentStart = now; segmentPhase = .event
        }
        guard let closed, Double(closed) >= Self.threshold * 1_000_000_000 else { return nil }
        let milliseconds = Int(closed / 1_000_000)
        if let lastReport, Double(now - min(now, lastReport)) < Self.minimumLogInterval * 1_000_000_000 {
            suppressed += 1
            worstSuppressed = max(worstSuppressed, milliseconds)
            return nil
        }
        let stall = Stall(milliseconds: milliseconds, phase: phase, suppressed: suppressed,
                          worstSuppressedMilliseconds: worstSuppressed)
        lastReport = now
        suppressed = 0
        worstSuppressed = 0
        return stall
    }

    /// The short, fixed-shape diagnostics line. It carries no title, URL or account detail.
    static func reason(for stall: Stall, playerActive: Bool) -> String {
        var line = "main thread stalled \(stall.milliseconds) ms in \(stall.phase.rawValue) player=\(playerActive ? "on" : "off")"
        if stall.suppressed > 0 {
            line += " (+\(stall.suppressed) more, worst \(stall.worstSuppressedMilliseconds) ms)"
        }
        return line
    }
}

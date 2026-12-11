import CoreFoundation
import Foundation

/// Always-on main-thread stall detector. Two observers on the main run loop timestamp each activity
/// (the early one sees every activity first; the late one runs after every other before-waiting
/// observer, so Core Animation's commit is measured and the kernel sleep that follows is not).
/// MainThreadHangPolicy turns the stamps into stalls over 100 ms, rate-limited into the always-on
/// DiagnosticsLog. It adds no thread, timer or wakeup: it only runs when the main thread already does.
///
/// It reports a stall when it ends, so a permanent deadlock is left to the termination receipt. A nested
/// run loop in a private mode that is not one of the common modes would be measured as one segment.
@MainActor
enum MainThreadHangWatchdog {
    private static var policy = MainThreadHangPolicy()
    private static var observers: [CFRunLoopObserver] = []

    static func install() {
        guard observers.isEmpty else { return }
        let all = CFRunLoopActivity.allActivities.rawValue
        let early = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, all, true, Int.min) { _, activity in
            MainThreadHangWatchdog.observe(early: activity)
        }
        let late = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue, true, Int.max
        ) { _, _ in
            MainThreadHangWatchdog.observeSleep()
        }
        guard let early, let late else { return }
        let main = CFRunLoopGetMain()
        CFRunLoopAddObserver(main, early, .commonModes)
        CFRunLoopAddObserver(main, late, .commonModes)
        observers = [early, late]
    }

    /// CFRunLoop calls observers on the thread of the run loop they are added to: here, always main.
    nonisolated private static func observe(early activity: CFRunLoopActivity) {
        let stamp = DispatchTime.now().uptimeNanoseconds
        let mapped: MainThreadHangPolicy.Activity?
        switch activity {
        case .entry: mapped = .entry
        case .beforeSources: mapped = .sources
        case .beforeWaiting: mapped = .commitStart
        case .afterWaiting: mapped = .wake
        case .exit: mapped = .exit
        default: mapped = nil   // beforeTimers only precedes beforeSources; it opens no new kind of work
        }
        guard let mapped else { return }
        MainActor.assumeIsolated { record(mapped, at: stamp) }
    }

    nonisolated private static func observeSleep() {
        let stamp = DispatchTime.now().uptimeNanoseconds
        MainActor.assumeIsolated { record(.sleep, at: stamp) }
    }

    private static func record(_ activity: MainThreadHangPolicy.Activity, at stamp: UInt64) {
        guard let stall = policy.observe(activity, at: stamp) else { return }
        DiagnosticsLog.log("hang", MainThreadHangPolicy.reason(
            for: stall, playerActive: FullscreenPlaybackGate.shared.playerActive))
    }
}

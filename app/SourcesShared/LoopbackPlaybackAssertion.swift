import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// An already-authorized local stream can request a short OS grant on app switch.
/// Return denial and expiration to the owner so it can stop its listener promptly.
#if canImport(UIKit)
@MainActor
#endif
enum LoopbackPlaybackAssertion {
    #if canImport(UIKit)
    private static var task: UIBackgroundTaskIdentifier = .invalid
    private static var generation: UUID?
    /// Depth of overlapping loopback begins. On the tvOS binge straddle the incoming player's `begin` fires
    /// before the outgoing player's `end`, so a plain held/not-held flag would let the outgoing `end` clear the
    /// assertion out from under the new stream. Counting keeps it held until the last loopback player ends.
    private static var depth = 0

    private static func isLoopback(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    /// Retire our state before calling UIKit, including a task still being acquired.
    private static func finishTask() {
        let retiringTask = task
        task = .invalid
        generation = nil
        guard retiringTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(retiringTask)
    }

    /// Begin the assertion iff `url` is a loopback stream. Depth-counted; a no-op for direct/debrid URLs.
    @discardableResult
    static func begin(for url: URL, onExpiration: @escaping @MainActor () -> Void = {}) -> Bool {
        guard isLoopback(url) else { return false }
        depth += 1
        guard depth == 1, task == .invalid else { return task != .invalid }   // start the OS task only on the 0 -> 1 transition
        let originalGeneration = UUID()
        generation = originalGeneration
        let acquiredTask = UIApplication.shared.beginBackgroundTask(withName: "vortx.playback.loopback") {
            // UIKit delivers expiration on MainActor. A retired grant cannot release a newer one.
            guard generation == originalGeneration else { return }
            depth = 0
            finishTask()
            onExpiration()
        }
        // Retain the original grant only if it survived synchronous expiration/reentry during acquisition.
        guard generation == originalGeneration, depth > 0 else {
            if acquiredTask != .invalid { UIApplication.shared.endBackgroundTask(acquiredTask) }
            return false
        }
        task = acquiredTask
        return acquiredTask != .invalid
    }

    /// End one loopback assertion. Safe to call unconditionally (player teardown / foreground); a no-op when
    /// nothing is held, so a stray/direct end can never underflow the count.
    static func end() {
        guard depth > 0 else { return }
        depth -= 1
        guard depth == 0 else { return }   // end the OS task only on the 1 -> 0 transition
        finishTask()
    }
    #else
    @discardableResult
    static func begin(for url: URL, onExpiration: @escaping @MainActor () -> Void = {}) -> Bool { false }
    static func end() {}
    #endif
}

import Foundation

/// Only the foreground on-demand renderer should stop its clock while tvOS
/// renegotiates HDMI. The temporary pause must never become viewer intent.
@MainActor protocol TVDisplayPlaybackParticipant: AnyObject {
    func holdForDisplaySwitch(until settled: @escaping @MainActor () -> Bool)
}

@MainActor final class TVDisplayPlaybackHold {
    private(set) var requestedPause: Bool?
    var isHolding: Bool { requestedPause != nil }
    private var settled: (@MainActor () -> Bool)?
    private var release: (@MainActor (Bool) -> Void)?
    private var turn = 0

    func begin(paused: Bool, until settled: @escaping @MainActor () -> Bool,
               release: @escaping @MainActor (Bool) -> Void) {
        // The criteria request and the system Start can both reach us. A
        // second Start cannot overwrite a Play/Pause or extend the deadline.
        guard !isHolding else { return }
        requestedPause = paused
        self.settled = settled
        self.release = release
        turn += 1
        poll(turn, since: ProcessInfo.processInfo.systemUptime)
    }

    /// Main queue timers on purpose. `Task.sleep` wakes through the shared background pool, and a
    /// busy pool once held a clip for 7.4 s when the display had settled long before.
    private func poll(_ owner: Int, since start: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(30)) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.turn == owner, self.isHolding else { return }
                self.tick(elapsed: ProcessInfo.processInfo.systemUptime - start)
                if self.isHolding { self.poll(owner, since: start) }
            }
        }
    }

    func updateIntent(paused: Bool) -> Bool {
        guard isHolding else { return false }
        requestedPause = paused
        return true
    }

    func tick(elapsed: TimeInterval) {
        // Same fail-open bound as the HLS master gate, even with a lost End.
        guard let release, let paused = requestedPause,
              elapsed >= 6 || settled?() == true else { return }
        invalidate()
        release(paused)
    }

    @discardableResult
    func invalidate() -> Bool? {
        turn += 1
        release = nil
        settled = nil
        defer { requestedPause = nil }
        return requestedPause
    }
}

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
    private var timer: Task<Void, Never>?

    func begin(paused: Bool, until settled: @escaping @MainActor () -> Bool,
               release: @escaping @MainActor (Bool) -> Void) {
        // The criteria request and the system Start can both reach us. A
        // second Start cannot overwrite a Play/Pause or extend the deadline.
        guard !isHolding else { return }
        requestedPause = paused
        self.settled = settled
        self.release = release
        let start = ProcessInfo.processInfo.systemUptime
        timer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(30)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.tick(elapsed: ProcessInfo.processInfo.systemUptime - start)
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
        timer?.cancel()
        timer = nil
        release = nil
        settled = nil
        defer { requestedPause = nil }
        return requestedPause
    }

    deinit { timer?.cancel() }
}

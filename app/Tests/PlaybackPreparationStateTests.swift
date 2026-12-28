import Foundation

private final class WaitCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func stop() { lock.withLock { count += 1 } }
    var calls: Int { lock.withLock { count } }
}

enum PlaybackPreparationStateTests {
    static func run() {
        var preparation = PlaybackPreparationState()
        precondition(!preparation.isActive)
        let automatic = preparation.begin()
        preparation.report(.usenet, for: automatic)
        precondition(preparation.step == .usenet && !preparation.canStopWaiting)
        let waiting = WaitCancellation()
        preparation.allowStop(for: automatic) { waiting.stop() }
        precondition(preparation.canStopWaiting)
        precondition(preparation.owner == automatic && preparation.isActive)
        preparation.stopWaiting(for: automatic)
        precondition(!preparation.isActive)
        preparation.cancel()
        precondition(waiting.calls == 1 && !preparation.canStopWaiting && preparation.step == .opening)
        let manual = preparation.begin()
        preparation.report(.existingDownload, for: manual)
        preparation.report(.checkingTorBox, for: automatic)
        preparation.allowStop(for: automatic) { preconditionFailure("A stale wait must not take control") }
        precondition(preparation.step == .existingDownload && !preparation.canStopWaiting)
        precondition(manual != automatic)
        preparation.finish(automatic)
        precondition(preparation.owner == manual && preparation.isActive,
                     "Canceled automatic cleanup must not release newer manual preparation")
        preparation.finish(UUID())
        precondition(preparation.owner == manual)
        let transferred = WaitCancellation()
        preparation.allowStop(for: manual) { transferred.stop() }
        preparation.stopWaiting(for: automatic)
        precondition(preparation.owner == manual && transferred.calls == 0)
        preparation.finishedWaiting(automatic)
        precondition(preparation.canStopWaiting)
        preparation.finishedWaiting(manual)
        precondition(preparation.isActive && preparation.step == .opening && !preparation.canStopWaiting)
        preparation.stopWaiting(for: manual)
        precondition(preparation.owner == manual && transferred.calls == 0)
        preparation.finish(manual)
        preparation.cancel()
        precondition(!preparation.isActive && transferred.calls == 0 && !preparation.canStopWaiting)
        preparation.finish(automatic)
        precondition(!preparation.isActive)
        let replacement = preparation.begin()
        preparation.finish(manual)
        precondition(preparation.owner == replacement)
        preparation.cancel()
        precondition(!preparation.isActive)
        print("PlaybackPreparationStateTests PASS (actual attempt-owned preparation)")
    }
}

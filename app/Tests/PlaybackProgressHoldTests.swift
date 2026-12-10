import Foundation

// The harness compiles the exact production `NativeForegroundSyncPolicy.PushQueue` declaration
// (sliced from NativeForegroundSyncPolicy.swift) with this file. Only time is a fixture.
@main
struct PlaybackProgressHoldTests {
    typealias Queue = NativeForegroundSyncPolicy.PushQueue
    static let t0 = Date(timeIntervalSince1970: 80_000)
    static func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    static func main() {
        unheldCadenceIsUnchanged()
        playbackHoldsProgressOnly()
        releaseFlushesHeldProgress()
        releaseWithoutPendingWorkDoesNothing()
        everyPlayerMustRelease()
        quickPauseResumeKeepsHolding()
        laterProgressUsesTheQuietWindow()
        flushCoversAnEngineFlushInTheSettleWindow()
        failureBackoffIsNeverShortened()
        staleHoldExpires()
        captureResetKeepsHolds()
        print("PASS playback holds progress-only uploads; pause/close flushes them; real edits never wait")
    }

    static func unheldCadenceIsUnchanged() {
        var queue = Queue()
        queue.request(progressOnly: true, at: t0)
        precondition(!queue.waitsForPlayback(at: t0))
        precondition(queue.nextUploadDelay(now: t0, failureBackoff: nil) == Queue.progressQuiet)
        queue.request(at: at(1))
        precondition(queue.nextUploadDelay(now: at(1), failureBackoff: nil) == Queue.urgentDelay)
    }

    static func playbackHoldsProgressOnly() {
        let player = UUID()
        var queue = Queue()
        queue.holdForPlayback(owner: player, at: t0)
        precondition(!queue.waitsForPlayback(at: t0), "nothing pending, nothing to hold")
        // Twenty-second reports for a whole film never reach the five-minute cap while held.
        for second in stride(from: 20.0, through: 7_200, by: 20) {
            queue.request(progressOnly: true, at: at(second))
            precondition(queue.waitsForPlayback(at: at(second)))
        }
        precondition(queue.waitsForPlayback(at: at(Queue.progressMaxWait * 20)))
        // A real edit during playback still uploads at the immediate cadence.
        queue.request(at: at(7_210))
        precondition(!queue.waitsForPlayback(at: at(7_210)))
        precondition(queue.nextUploadDelay(now: at(7_210), failureBackoff: nil) == Queue.urgentDelay)
        let uploaded = queue.generation
        queue.acknowledge(uploaded, accepted: true)
        precondition(!queue.hasPendingPush && !queue.waitsForPlayback(at: at(7_215)))
    }

    static func releaseFlushesHeldProgress() {
        let player = UUID()
        var queue = Queue()
        queue.holdForPlayback(owner: player, at: t0)
        queue.request(progressOnly: true, at: at(20))
        queue.request(progressOnly: true, at: at(400))
        precondition(queue.releasePlayback(owner: player, at: at(410)), "pending progress must restart a worker")
        precondition(!queue.waitsForPlayback(at: at(410)))
        precondition(queue.nextUploadDelay(now: at(410), failureBackoff: nil) == Queue.playbackReleaseSettle)
        precondition(queue.nextUploadDelay(now: at(410 + Queue.playbackReleaseSettle), failureBackoff: nil) == 0)
        precondition(Queue.playbackReleaseSettle < Queue.progressQuiet)
        queue.acknowledge(queue.generation, accepted: true)
        precondition(!queue.hasPendingPush)
    }

    static func releaseWithoutPendingWorkDoesNothing() {
        let player = UUID()
        var queue = Queue()
        precondition(!queue.releasePlayback(owner: player, at: t0), "an unknown owner releases nothing")
        queue.holdForPlayback(owner: player, at: t0)
        precondition(!queue.releasePlayback(owner: player, at: at(5)), "nothing pending: no worker to start")
    }

    static func everyPlayerMustRelease() {
        let first = UUID(), second = UUID()
        var queue = Queue()
        queue.holdForPlayback(owner: first, at: t0)
        queue.holdForPlayback(owner: second, at: t0)
        queue.request(progressOnly: true, at: at(20))
        precondition(!queue.releasePlayback(owner: first, at: at(30)))
        precondition(queue.waitsForPlayback(at: at(30)), "an overlapping player still holds")
        precondition(queue.releasePlayback(owner: second, at: at(31)))
        precondition(!queue.waitsForPlayback(at: at(31)))
    }

    static func quickPauseResumeKeepsHolding() {
        let player = UUID()
        var queue = Queue()
        queue.holdForPlayback(owner: player, at: t0)
        queue.request(progressOnly: true, at: at(20))
        precondition(queue.releasePlayback(owner: player, at: at(30)))
        // Resumed inside the settle window: the flush is withdrawn and playback holds again.
        queue.holdForPlayback(owner: player, at: at(31))
        precondition(queue.waitsForPlayback(at: at(31 + Queue.playbackReleaseSettle)))
        precondition(queue.releasePlayback(owner: player, at: at(90)))
        precondition(queue.nextUploadDelay(now: at(90), failureBackoff: nil) == Queue.playbackReleaseSettle)
    }

    static func laterProgressUsesTheQuietWindow() {
        let player = UUID()
        var queue = Queue()
        queue.holdForPlayback(owner: player, at: t0)
        queue.request(progressOnly: true, at: at(20))
        _ = queue.releasePlayback(owner: player, at: at(30))
        queue.acknowledge(queue.generation, accepted: true)
        // A seek while paused ten minutes later is ordinary progress, not part of the old flush.
        queue.request(progressOnly: true, at: at(630))
        precondition(queue.nextUploadDelay(now: at(630), failureBackoff: nil) == Queue.progressQuiet)
    }

    static func flushCoversAnEngineFlushInTheSettleWindow() {
        let player = UUID()
        var queue = Queue()
        queue.holdForPlayback(owner: player, at: t0)
        // Nothing pending at the pause, but the engine's pause flush commits progress just after.
        precondition(!queue.releasePlayback(owner: player, at: at(100)))
        queue.request(progressOnly: true, at: at(101))
        let delay = queue.nextUploadDelay(now: at(101), failureBackoff: nil)!
        precondition(abs(delay - (Queue.playbackReleaseSettle - 1)) < 0.000_1)
    }

    static func failureBackoffIsNeverShortened() {
        let player = UUID()
        var queue = Queue()
        queue.holdForPlayback(owner: player, at: t0)
        queue.request(progressOnly: true, at: at(20))
        _ = queue.releasePlayback(owner: player, at: at(30))
        precondition(queue.nextUploadDelay(now: at(30), failureBackoff: 10) == 10)
    }

    static func staleHoldExpires() {
        let player = UUID()
        var queue = Queue()
        queue.holdForPlayback(owner: player, at: t0)
        queue.request(progressOnly: true, at: at(20))
        precondition(queue.waitsForPlayback(at: at(Queue.maxPlaybackHold - 1)))
        // A player that never released cannot strand progress for the rest of the session.
        precondition(!queue.waitsForPlayback(at: at(Queue.maxPlaybackHold)))
    }

    static func captureResetKeepsHolds() {
        let player = UUID()
        var queue = Queue()
        queue.holdForPlayback(owner: player, at: t0)
        queue.request(progressOnly: true, at: at(20))
        var reset = queue.resetKeepingPlaybackHolds()
        precondition(!reset.hasPendingPush && reset.generation == 0, "an account change drops the old account's work")
        reset.request(progressOnly: true, at: at(40))
        precondition(reset.waitsForPlayback(at: at(40)), "the device is still playing")
        precondition(reset.releasePlayback(owner: player, at: at(50)))
    }
}

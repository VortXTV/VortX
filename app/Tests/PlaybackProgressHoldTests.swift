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
        shortPauseThenResumeUploadsNothing()
        longPauseUploadsExactlyOnce()
        closeKeepsTheShortSettle()
        closingAPausedPlayerBringsTheFlushForward()
        laterProgressUsesTheQuietWindow()
        flushCoversAnEngineFlushInTheSettleWindow()
        failureBackoffIsNeverShortened()
        staleHoldExpires()
        captureResetKeepsHolds()
        aPlayingPlayerIsVisibleToTheQuitUpload()
        backgroundPlaybackKeepsTheProgressWindows()
        aBackgroundPauseSettlesLikeAnyOther()
        print("PASS playback holds progress-only uploads; pause/close flushes them; real edits never wait")
    }

    static func unheldCadenceIsUnchanged() {
        var queue = Queue()
        queue.request(progressOnly: true, at: t0)
        precondition(!queue.waitsForPlayback(at: t0, foreground: true))
        precondition(queue.nextUploadDelay(now: t0, failureBackoff: nil) == Queue.progressQuiet)
        queue.request(at: at(1))
        precondition(queue.nextUploadDelay(now: at(1), failureBackoff: nil) == Queue.urgentDelay)
    }

    static func playbackHoldsProgressOnly() {
        let player = UUID()
        var queue = Queue()
        queue.holdForPlayback(owner: player, at: t0)
        precondition(!queue.waitsForPlayback(at: t0, foreground: true), "nothing pending, nothing to hold")
        // Twenty-second reports for a whole film never reach the five-minute cap while held.
        for second in stride(from: 20.0, through: 7_200, by: 20) {
            queue.request(progressOnly: true, at: at(second))
            precondition(queue.waitsForPlayback(at: at(second), foreground: true))
        }
        precondition(queue.waitsForPlayback(at: at(Queue.progressMaxWait * 20), foreground: true))
        // A real edit during playback still uploads at the immediate cadence.
        queue.request(at: at(7_210))
        precondition(!queue.waitsForPlayback(at: at(7_210), foreground: true))
        precondition(queue.nextUploadDelay(now: at(7_210), failureBackoff: nil) == Queue.urgentDelay)
        let uploaded = queue.generation
        queue.acknowledge(uploaded, accepted: true)
        precondition(!queue.hasPendingPush && !queue.waitsForPlayback(at: at(7_215), foreground: true))
    }

    static func releaseFlushesHeldProgress() {
        let player = UUID()
        var queue = Queue()
        queue.holdForPlayback(owner: player, at: t0)
        queue.request(progressOnly: true, at: at(20))
        queue.request(progressOnly: true, at: at(400))
        precondition(queue.releasePlayback(owner: player, at: at(410)), "pending progress must restart a worker")
        precondition(!queue.waitsForPlayback(at: at(410), foreground: true))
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
        precondition(queue.waitsForPlayback(at: at(30), foreground: true), "an overlapping player still holds")
        precondition(queue.releasePlayback(owner: second, at: at(31)))
        precondition(!queue.waitsForPlayback(at: at(31), foreground: true))
    }

    static func quickPauseResumeKeepsHolding() {
        let player = UUID()
        var queue = Queue()
        queue.holdForPlayback(owner: player, at: t0)
        queue.request(progressOnly: true, at: at(20))
        precondition(queue.releasePlayback(owner: player, at: at(30)))
        // Resumed inside the settle window: the flush is withdrawn and playback holds again.
        queue.holdForPlayback(owner: player, at: at(31))
        precondition(queue.waitsForPlayback(at: at(31 + Queue.playbackReleaseSettle), foreground: true))
        precondition(queue.releasePlayback(owner: player, at: at(90)))
        precondition(queue.nextUploadDelay(now: at(90), failureBackoff: nil) == Queue.playbackReleaseSettle)
    }

    /// The production upload worker's decisions (VortXSyncManager.requestSyncSoon) with time as a fixture:
    /// exit while playback holds, sleep the queue's delay, check again, then upload and acknowledge.
    /// `resume` is the viewer pressing play at that time; it lands only if the worker is still asleep then.
    /// Returns the upload times.
    static func runWorker(_ queue: inout Queue, from start: TimeInterval,
                          resume: (at: TimeInterval, owner: UUID)? = nil,
                          foreground: Bool = true) -> [TimeInterval] {
        var now = start
        var uploads: [TimeInterval] = []
        var resume = resume
        while true {
            if queue.waitsForPlayback(at: at(now), foreground: foreground) { return uploads }
            guard let delay = queue.nextUploadDelay(now: at(now), failureBackoff: nil) else { return uploads }
            now += delay
            if let play = resume, play.at <= now {
                queue.holdForPlayback(owner: play.owner, at: at(play.at))
                resume = nil
            }
            if queue.waitsForPlayback(at: at(now), foreground: foreground) { return uploads }
            if let remaining = queue.nextUploadDelay(now: at(now), failureBackoff: nil),
               remaining > 0.05, !queue.hasUrgentPush { continue }
            uploads.append(now)
            queue.acknowledge(queue.generation, accepted: true)
            if !queue.hasPendingPush { return uploads }
        }
    }

    static func shortPauseThenResumeUploadsNothing() {
        let player = UUID()
        var queue = Queue()
        queue.holdForPlayback(owner: player, at: t0)
        queue.request(progressOnly: true, at: at(20))
        precondition(queue.releasePlayback(owner: player, settle: Queue.playbackPauseSettle, at: at(30)))
        precondition(queue.nextUploadDelay(now: at(30), failureBackoff: nil) == Queue.playbackPauseSettle)
        // The viewer plays again three seconds later, while the pause worker is still asleep.
        let uploads = runWorker(&queue, from: 30, resume: (at: 33, owner: player))
        precondition(uploads.isEmpty, "a three second pause must not upload the account")
        precondition(queue.hasPendingPush && queue.waitsForPlayback(at: at(30 + Queue.playbackPauseSettle), foreground: true))
        // Playback reports keep arriving; each later worker exits on the hold without uploading.
        queue.request(progressOnly: true, at: at(53))
        precondition(runWorker(&queue, from: 53).isEmpty)
    }

    static func longPauseUploadsExactlyOnce() {
        precondition(Queue.playbackPauseSettle == 30)
        let player = UUID()
        var queue = Queue()
        queue.holdForPlayback(owner: player, at: t0)
        queue.request(progressOnly: true, at: at(20))
        precondition(queue.releasePlayback(owner: player, settle: Queue.playbackPauseSettle, at: at(30)))
        // The engine's own pause flush commits the paused position just after the release.
        queue.request(progressOnly: true, at: at(30.5))
        precondition(runWorker(&queue, from: 30.5) == [30 + Queue.playbackPauseSettle], "one upload, at the pause settle")
        precondition(!queue.hasPendingPush && queue.nextUploadDelay(now: at(600), failureBackoff: nil) == nil)
        // Playing again after the long pause holds as before; the next pause uploads once more.
        queue.holdForPlayback(owner: player, at: at(900))
        queue.request(progressOnly: true, at: at(920))
        precondition(runWorker(&queue, from: 920).isEmpty)
        precondition(queue.releasePlayback(owner: player, settle: Queue.playbackPauseSettle, at: at(930)))
        precondition(runWorker(&queue, from: 930) == [930 + Queue.playbackPauseSettle])
    }

    static func closeKeepsTheShortSettle() {
        precondition(Queue.playbackReleaseSettle == Queue.urgentDelay && Queue.playbackReleaseSettle < Queue.playbackPauseSettle)
        let player = UUID()
        var queue = Queue()
        queue.holdForPlayback(owner: player, at: t0)
        queue.request(progressOnly: true, at: at(20))
        precondition(queue.releasePlayback(owner: player, settle: Queue.playbackReleaseSettle, at: at(30)))
        precondition(runWorker(&queue, from: 30) == [30 + Queue.playbackReleaseSettle])
    }

    static func closingAPausedPlayerBringsTheFlushForward() {
        let player = UUID(), other = UUID()
        var queue = Queue()
        queue.holdForPlayback(owner: player, at: t0)
        queue.request(progressOnly: true, at: at(20))
        precondition(queue.releasePlayback(owner: player, settle: Queue.playbackPauseSettle, at: at(30)))
        // Closed five seconds into the pause: the close settle wins and a worker must restart for it.
        precondition(queue.releasePlayback(owner: player, settle: Queue.playbackReleaseSettle, at: at(35)))
        precondition(runWorker(&queue, from: 35) == [35 + Queue.playbackReleaseSettle])
        // The flush is done: a later close of the same paused player has nothing to bring forward.
        precondition(!queue.releasePlayback(owner: player, settle: Queue.playbackReleaseSettle, at: at(50)))

        // A close never moves a flush later, and never flushes under another playing player.
        var late = Queue()
        late.holdForPlayback(owner: player, at: t0)
        late.request(progressOnly: true, at: at(20))
        _ = late.releasePlayback(owner: player, settle: Queue.playbackPauseSettle, at: at(30))
        precondition(!late.releasePlayback(owner: player, settle: Queue.playbackReleaseSettle, at: at(59)))
        precondition(late.nextUploadDelay(now: at(59), failureBackoff: nil) == 1)
        var shared = Queue()
        shared.holdForPlayback(owner: player, at: t0)
        shared.holdForPlayback(owner: other, at: t0)
        shared.request(progressOnly: true, at: at(20))
        precondition(!shared.releasePlayback(owner: player, settle: Queue.playbackPauseSettle, at: at(30)))
        precondition(!shared.releasePlayback(owner: player, settle: Queue.playbackReleaseSettle, at: at(35)))
        precondition(shared.waitsForPlayback(at: at(35), foreground: true), "the other player is still playing")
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
        precondition(queue.waitsForPlayback(at: at(Queue.maxPlaybackHold - 1), foreground: true))
        // A player that never released cannot strand progress for the rest of the session.
        precondition(!queue.waitsForPlayback(at: at(Queue.maxPlaybackHold), foreground: true))
    }

    static func captureResetKeepsHolds() {
        let player = UUID()
        var queue = Queue()
        queue.holdForPlayback(owner: player, at: t0)
        queue.request(progressOnly: true, at: at(20))
        var reset = queue.resetKeepingPlaybackHolds()
        precondition(!reset.hasPendingPush && reset.generation == queue.generation, "forget old work without reusing its receipt")
        reset.request(progressOnly: true, at: at(40))
        reset.acknowledge(queue.generation, accepted: true)
        precondition(reset.hasPendingPush, "a late upload from the prior sign-in must not clear new progress")
        precondition(reset.waitsForPlayback(at: at(40), foreground: true), "the device is still playing")
        precondition(reset.releasePlayback(owner: player, at: at(50)))
        var relogin = queue.resetKeepingPlaybackHolds()
        relogin.request()
        relogin.acknowledge(queue.generation, accepted: true)
        precondition(relogin.hasPendingPush, "a new edit during the old upload must still travel")
        relogin.acknowledge(relogin.generation, accepted: true)
        precondition(!relogin.hasPendingPush)
    }

    static func aPlayingPlayerIsVisibleToTheQuitUpload() {
        let player = UUID()
        var queue = Queue()
        precondition(!queue.holdsPlayback)
        // Playing with nothing reported yet: the queue has no pending work, but the player holds progress.
        queue.holdForPlayback(owner: player, at: t0)
        precondition(queue.holdsPlayback && !queue.hasPendingPush)
        precondition(queue.resetKeepingPlaybackHolds().holdsPlayback, "an account change does not stop the player")
        // A hold past its expiry no longer delays uploads, but the player is still up.
        queue.request(progressOnly: true, at: at(20))
        precondition(queue.holdsPlayback && !queue.waitsForPlayback(at: at(Queue.maxPlaybackHold), foreground: true))
        _ = queue.releasePlayback(owner: player, settle: Queue.playbackPauseSettle, at: at(30))
        precondition(!queue.holdsPlayback, "a paused player's progress is pending work, not a hold")
    }

    /// A playing player's twenty-second progress reports, each starting the production worker when none is
    /// asleep (VortXSyncManager.requestSyncSoon), for `foreground` as the app is. Returns the upload times.
    static func playWithReports(_ queue: inout Queue, until end: TimeInterval, foreground: Bool) -> [TimeInterval] {
        var uploads: [TimeInterval] = []
        var wake: TimeInterval?
        for report in stride(from: 20.0, through: end, by: 20) {
            while let woke = wake, woke <= report {
                wake = nil
                if queue.waitsForPlayback(at: at(woke), foreground: foreground) { break }
                if let remaining = queue.nextUploadDelay(now: at(woke), failureBackoff: nil),
                   remaining > 0.05, !queue.hasUrgentPush {
                    wake = woke + remaining
                    continue
                }
                uploads.append(woke)
                queue.acknowledge(queue.generation, accepted: true)
            }
            queue.request(progressOnly: true, at: at(report))
            if wake == nil, !queue.waitsForPlayback(at: at(report), foreground: foreground),
               let delay = queue.nextUploadDelay(now: at(report), failureBackoff: nil) {
                wake = report + delay
            }
        }
        return uploads
    }

    static func backgroundPlaybackKeepsTheProgressWindows() {
        let player = UUID()
        var visible = Queue()
        visible.holdForPlayback(owner: player, at: t0)
        precondition(playWithReports(&visible, until: 3_600, foreground: true).isEmpty,
                     "a visible player uploads nothing while it plays")
        // Audio or Picture in Picture after the app left the foreground: no picture of ours can hitch, and
        // the process may be suspended before any later flush, so progress uploads once per progressMaxWait.
        var background = Queue()
        background.holdForPlayback(owner: player, at: t0)
        let uploads = playWithReports(&background, until: 3_600, foreground: false)
        precondition(uploads.first == 20 + Queue.progressMaxWait, "the first upload waits out the progress window")
        precondition(uploads.count == 11 && zip(uploads, uploads.dropFirst()).allSatisfy { $1 - $0 == Queue.progressMaxWait },
                     "an hour of background playback uploads every progressMaxWait, found \(uploads)")
        // The hold itself is kept: back in the foreground the same playing player holds again.
        background.request(progressOnly: true, at: at(3_620))
        precondition(background.holdsPlayback && !background.waitsForPlayback(at: at(3_620), foreground: false))
        precondition(background.waitsForPlayback(at: at(3_620), foreground: true))
        // A real edit still never waits, in either state.
        background.request(at: at(3_625))
        precondition(!background.waitsForPlayback(at: at(3_625), foreground: true))
    }

    static func aBackgroundPauseSettlesLikeAnyOther() {
        // The queue has no shorter background settle: the sync manager uploads a background pause or close
        // at once under a background task instead of sleeping this out (the process may not live that long).
        let player = UUID()
        var queue = Queue()
        queue.holdForPlayback(owner: player, at: t0)
        queue.request(progressOnly: true, at: at(20))
        precondition(runWorker(&queue, from: 20, foreground: false) == [20 + Queue.progressQuiet],
                     "one unreported stretch in the background uploads after the quiet window")
        queue.request(progressOnly: true, at: at(100))
        precondition(queue.releasePlayback(owner: player, settle: Queue.playbackPauseSettle, at: at(110)))
        precondition(queue.nextUploadDelay(now: at(110), failureBackoff: nil) == Queue.playbackPauseSettle)
    }
}

// Deterministic contract for AVPlayer's item-replacement admission policy.
//
//   xcrun swiftc -strict-concurrency=complete -warnings-as-errors \
//     -o /tmp/avplayer-mid-playback-recovery-policy-test \
//     app/Sources/Player/PlayerStallPolicy.swift app/Sources/Player/AudioLanguagePolicy.swift \
//     app/Tests/AVPlayerMidPlaybackRecoveryPolicyTests.swift \
//     && /tmp/avplayer-mid-playback-recovery-policy-test

import Foundation

@MainActor private var failures = 0

@MainActor private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() {
        print("PASS  \(name)")
    } else {
        failures += 1
        print("FAIL  \(name)")
    }
}

@main
@MainActor
enum AVPlayerMidPlaybackRecoveryPolicyTests {
    private static let generation: UInt64 = 41

    static func main() {
        minimizeStallsRequiresAProvenBufferOrRetainedMount()
        waitingProducerProgressRetainsCurrentItem()
        userPauseIsAbsoluteRetain()
        insufficientPublishedTailRetainsCurrentItem()
        terminalEvidenceStaysTerminal()
        completedProducerDoesNotAbandonTheLastThirtyTwoSeconds()
        onlyOneReplacementIsAllowedUntilRecovery()
        producerProgressHasWatchdogIntervalMeaning()
        consumerWedgeAndSourceStarvationAreDistinct()
        eventOwnedProducerReceiptsRequirePostEventAdvance()
        boundedHardStallEscalates()
        hardStallProgressResetsEscalationOrigin()
        newGenerationAndTimeBasedStableProgressResetBudget()
        staleOwnershipIsFenced()

        print("===== FAILURES: \(failures) =====")
        exit(failures == 0 ? 0 : 1)
    }

    private static func minimizeStallsRequiresAProvenBufferOrRetainedMount() {
        var wait = AVPlayerBufferedWait()
        func poll(_ now: Double, _ ahead: Double = 5, at position: Double = 77, rate: Double = 1,
                  empty: Bool = false, window: ClosedRange<Double>? = nil,
                  item: UInt64 = generation) -> AVPlayerBufferedWait.Action {
            wait.poll(generation: item, position: position, now: now, rate: rate,
                      loadedAhead: ahead, bufferEmpty: empty, healthyWindow: window)
        }
        check("no wait before an eligible first frame", poll(8) == .none)
        wait.begin(generation: generation, position: 77, now: 100)
        check("brief waits stay with AVFoundation", poll(105.999) == .none)
        wait.begin(generation: generation, position: 77, now: 105)
        check("buffering reason chatter preserves the original observation", poll(106) == .resume)
        check("no repeated rate commands while frozen", poll(111) == .observe)
        check("no item replacement while a resume is settling", poll(111.99, window: 30...130) == .observe)
        check("twelve-second wait with a retained tail can use the normal recovery",
              poll(112, window: 30...130) == .requestReplacement)
        wait.end()
        check("pause or seek clears the early recovery window", poll(113) == .none)
        wait.begin(generation: generation, position: 77, now: 115)
        check("a brief transport flip cannot re-arm immediate playback", poll(121) == .observe)
        check("a position change retires old evidence", poll(127, at: 78, window: 30...130) == .none)
        check("returning to the baseline is not new evidence", poll(128) == .none)
        wait.begin(generation: generation, position: 77, now: 150)
        check("stale generations cannot resume a new item", poll(156, item: 42) == .none)
        wait.begin(generation: generation, position: 77, now: 200)
        check("clock movement is required before another immediate play", poll(206) == .observe)
        wait.begin(generation: 42, position: 77, now: 300)
        check("a missing contiguous range never authorizes immediate play", poll(306, .nan, item: 42) == .observe)
        check("empty means empty even with a stale loaded range", poll(306, empty: true, item: 42) == .observe)
        check("real wall-clock cushion accounts for playback speed", poll(306, 5, rate: 2, item: 42) == .observe)
        check("invalid speed fails closed", poll(306, rate: .infinity, item: 42) == .none)
        wait.begin(generation: 42, position: 77, now: 400)
        check("no proactive replacement before the wedge threshold",
              poll(411.999, 0, window: 30...130, item: 42) == .observe)
        check("an evicted playhead cannot be restored", poll(412, 0, window: 78...130, item: 42) == .observe)
        check("a starving producer is left intact", poll(412, 0, window: 30...86.9, item: 42) == .observe)
        check("raw and remote streams do not get early replacements", poll(412, 0, item: 42) == .observe)
        check("a proven mount reaches recovery while the consumer is empty",
              poll(412, 0, window: 30...87, item: 42) == .requestReplacement)
        check("a late foreground sample stays with the general watchdog", poll(440, item: 42) == .none)
    }

    private static func evidence(
        ownershipMatches: Bool = true,
        playbackRequested: Bool = true,
        hasPreviousProgressSample: Bool = true,
        producerProgressed: Bool = false,
        inputOpenInFlight: Bool = false,
        playlistProgressed: Bool = false,
        surfaceStalled: Bool = true,
        surfaceStallElapsedSeconds: TimeInterval = 0,
        publishedAheadSeconds: Double = 15,
        terminalProof: AVPlayerMidPlaybackRecoveryPolicy.TerminalProof = .none,
        retained: Bool = false
    ) -> AVPlayerMidPlaybackRecoveryPolicy.Evidence {
        .init(
            generation: generation,
            ownershipMatches: ownershipMatches,
            playbackRequested: playbackRequested,
            isLocalRemux: true,
            hasPreviousProgressSample: hasPreviousProgressSample,
            producerProgressed: producerProgressed,
            inputOpenInFlight: inputOpenInFlight,
            playlistProgressed: playlistProgressed,
            surfaceStalled: surfaceStalled,
            surfaceStallElapsedSeconds: surfaceStallElapsedSeconds,
            publishedAheadSeconds: publishedAheadSeconds,
            terminalProof: terminalProof, finalizedWindowContainsPosition: retained)
    }

    private static func waitingProducerProgressRetainsCurrentItem() {
        check(
            "a waiting local remux whose producer advances retains the current item",
            AVPlayerMidPlaybackRecoveryPolicy.action(
                evidence: evidence(producerProgressed: true),
                replacementAlreadyUsed: false) == .retain(.producerProgress))
        check(
            "a first watchdog sample records evidence instead of replacing speculatively",
            AVPlayerMidPlaybackRecoveryPolicy.action(
                evidence: evidence(hasPreviousProgressSample: false),
                replacementAlreadyUsed: false) == .retain(.missingProgressEvidence))
        check(
            "an input open still in flight retains the current item",
            AVPlayerMidPlaybackRecoveryPolicy.action(
                evidence: evidence(inputOpenInFlight: true),
                replacementAlreadyUsed: false) == .retain(.inputInFlight))
        check(
            "a growing published playlist retains the current item",
            AVPlayerMidPlaybackRecoveryPolicy.action(
                evidence: evidence(playlistProgressed: true),
                replacementAlreadyUsed: false) == .retain(.playlistProgress))
    }

    private static func userPauseIsAbsoluteRetain() {
        check(
            "a deliberate pause cannot trigger replacement even with a terminal receipt",
            AVPlayerMidPlaybackRecoveryPolicy.action(
                evidence: evidence(
                    playbackRequested: false,
                    terminalProof: .producerFailed),
                replacementAlreadyUsed: false) == .retain(.userPaused))
    }

    private static func insufficientPublishedTailRetainsCurrentItem() {
        check(
            "a surface stall without ten seconds of published media cannot replace",
            AVPlayerMidPlaybackRecoveryPolicy.action(
                evidence: evidence(publishedAheadSeconds: 9.999),
                replacementAlreadyUsed: false) == .retain(.insufficientPublishedTail))
    }

    private static func completedProducerDoesNotAbandonTheLastThirtyTwoSeconds() {
        typealias Policy = AVPlayerMidPlaybackRecoveryPolicy
        var wait = AVPlayerBufferedWait()
        wait.begin(generation: 5, position: 22.373, now: 100)
        func probe(_ item: UInt64, _ now: Double) -> AVPlayerBufferedWait.Action {
            wait.poll(generation: item, position: 22.373, now: now, rate: 1, loadedAhead: 0,
                      bufferEmpty: true, healthyWindow: 0...54.464, finalized: true)
        }
        check("a previous item cannot consume a replacement", probe(1, 108) == .none)
        wait.begin(generation: 5, position: 22.373, now: 100)
        check("normal waits at the end of production are left alone", probe(5, 107.999) == .observe)
        check("the newly rendered item can recover its retained tail", probe(5, 108) == .requestReplacement)
        let stall = evidence(surfaceStallElapsedSeconds: 8, publishedAheadSeconds: 32.091,
                             terminalProof: .producerEnded, retained: true)
        check("one new item at the same position", Policy.action(evidence: stall,
              replacementAlreadyUsed: false) == .replaceFreshItem)
        check("the same mount cannot repeatedly replace", Policy.action(evidence: stall,
              replacementAlreadyUsed: true) == .terminal(.producerEnded))
        check("no replacement if the last sample has aired",
              Policy.action(evidence: evidence(surfaceStallElapsedSeconds: 80, publishedAheadSeconds: 0,
                  terminalProof: .producerEnded, retained: true), replacementAlreadyUsed: false) == .terminal(.producerEnded))
        check("a paused viewer stays paused",
              Policy.action(evidence: evidence(playbackRequested: false, surfaceStallElapsedSeconds: 30,
                  terminalProof: .producerEnded, retained: true), replacementAlreadyUsed: false) == .retain(.userPaused))
    }

    private static func terminalEvidenceStaysTerminal() {
        check(
            "producer completion remains a terminal outcome",
            AVPlayerMidPlaybackRecoveryPolicy.action(
                evidence: evidence(terminalProof: .producerEnded),
                replacementAlreadyUsed: false) == .terminal(.producerEnded))
        check(
            "failed AVPlayer item remains a terminal outcome",
            AVPlayerMidPlaybackRecoveryPolicy.action(
                evidence: evidence(terminalProof: .itemFailed),
                replacementAlreadyUsed: false) == .terminal(.itemFailed))
    }

    private static func onlyOneReplacementIsAllowedUntilRecovery() {
        check(
            "a proven surface stall with a published tail authorizes one fresh item",
            AVPlayerMidPlaybackRecoveryPolicy.action(
                evidence: evidence(),
                replacementAlreadyUsed: false) == .replaceFreshItem)
        check(
            "the same generation cannot spend a second replacement immediately",
            AVPlayerMidPlaybackRecoveryPolicy.action(
                evidence: evidence(),
                replacementAlreadyUsed: true) == .retain(.replacementAlreadyUsed))
    }

    private static func producerProgressHasWatchdogIntervalMeaning() {
        // The engine samples producer counters at recovery decisions, not at every 4 Hz presentation tick.
        // A same-item rebuffer can therefore prove producer motion across a real interval and retain its
        // selections instead of being mistaken for a frozen renderer.
        check(
            "producer movement suppresses replacement after a real watchdog interval",
            AVPlayerMidPlaybackRecoveryPolicy.action(
                evidence: evidence(producerProgressed: true, playlistProgressed: true),
                replacementAlreadyUsed: false) == .retain(.producerProgress))
    }

    private static func consumerWedgeAndSourceStarvationAreDistinct() {
        let threshold = AVPlayerMidPlaybackRecoveryPolicy.consumerWedgeRecoverySeconds
        check(
            "a frozen AVPlayer clock with post-sample producer progress admits one consumer-wedge replacement",
            AVPlayerMidPlaybackRecoveryPolicy.action(
                evidence: evidence(
                    producerProgressed: true,
                    surfaceStallElapsedSeconds: threshold,
                    publishedAheadSeconds: 10),
                replacementAlreadyUsed: false) == .replaceFreshItem)
        check(
            "a frozen clock with a rich published tail admits recovery even without a prior watchdog baseline",
            AVPlayerMidPlaybackRecoveryPolicy.action(
                evidence: evidence(
                    hasPreviousProgressSample: false,
                    surfaceStallElapsedSeconds: threshold,
                    publishedAheadSeconds: 10),
                replacementAlreadyUsed: false) == .replaceFreshItem)
        check(
            "a source-starved no-progress mount without a useful tail does not reload at the consumer threshold",
            AVPlayerMidPlaybackRecoveryPolicy.action(
                evidence: evidence(
                    surfaceStallElapsedSeconds: threshold,
                    publishedAheadSeconds: 0),
                replacementAlreadyUsed: false) == .retain(.insufficientPublishedTail))
        check(
            "an input-open producer remains non-destructive even with a frozen surface and rich tail",
            AVPlayerMidPlaybackRecoveryPolicy.action(
                evidence: evidence(
                    inputOpenInFlight: true,
                    surfaceStallElapsedSeconds: threshold,
                    publishedAheadSeconds: 30),
                replacementAlreadyUsed: false) == .retain(.inputInFlight))
    }

    private static func eventOwnedProducerReceiptsRequirePostEventAdvance() {
        let event = AVPlayerEventRecoveryPolicy.ProducerReceipt(
            producedBytes: 100, inputBytesRead: 100, segmentCount: 2,
            initPublished: true, signalingPublished: true)
        check(
            "an item-end without a post-event producer advance cannot replace",
            !AVPlayerEventRecoveryPolicy.producerAdvanced(from: event, to: event))
        check(
            "a later playlist advance authorizes an event-owned recovery observation",
            AVPlayerEventRecoveryPolicy.playlistAdvanced(
                from: event,
                to: .init(producedBytes: 100, inputBytesRead: 100, segmentCount: 3,
                          initPublished: true, signalingPublished: true)))
        check(
            "event bytes and input reads without a newly closed playlist segment cannot admit immediate replacement",
            !AVPlayerEventRecoveryPolicy.playlistAdvanced(
                from: event,
                to: .init(producedBytes: 200, inputBytesRead: 200, segmentCount: 2,
                          initPublished: true, signalingPublished: true)))
        check(
            "a byte-budget-parked producer with a rich current window remains recoverable after bounded polling",
            AVPlayerEventRecoveryPolicy.admitsFreshItem(
                producerAdvanced: false,
                inputOpenInFlight: false,
                publishedAheadSeconds: 0,
                publishedWindowSeconds: AVPlayerEventRecoveryPolicy.usefulPublishedWindowSeconds))
        check(
            "a source-starved event without advance or useful current window cannot reload",
            !AVPlayerEventRecoveryPolicy.admitsFreshItem(
                producerAdvanced: false,
                inputOpenInFlight: false,
                publishedAheadSeconds: 0,
                publishedWindowSeconds: 0))
        check(
            "an input-open event cannot reload even after a producer advance",
            !AVPlayerEventRecoveryPolicy.admitsFreshItem(
                producerAdvanced: true,
                inputOpenInFlight: true,
                publishedAheadSeconds: 30,
                publishedWindowSeconds: 30))
        check(
            "a stale event receipt cannot manufacture an advance for a newer identical generation",
            !AVPlayerEventRecoveryPolicy.producerAdvanced(
                from: .init(producedBytes: 200, inputBytesRead: 200, segmentCount: 4,
                            initPublished: true, signalingPublished: true),
                to: event))
    }

    private static func boundedHardStallEscalates() {
        let deadline = AVPlayerMidPlaybackRecoveryPolicy.sustainedSurfaceStallEscalationSeconds
        check(
            "a non-local frozen AVPlayer path escalates after the bounded hard-stall window",
            AVPlayerMidPlaybackRecoveryPolicy.action(
                evidence: evidence(
                    surfaceStallElapsedSeconds: deadline,
                    publishedAheadSeconds: 0
                ).withLocalRemux(false),
                replacementAlreadyUsed: false) == .terminal(.sustainedSurfaceStall))
        check(
            "one instant before the escalation edge still retains the non-local player",
            AVPlayerMidPlaybackRecoveryPolicy.action(
                evidence: evidence(
                    surfaceStallElapsedSeconds: deadline - 0.001,
                    publishedAheadSeconds: 0
                ).withLocalRemux(false),
                replacementAlreadyUsed: false) == .retain(.nonLocalRemux))
        check(
            "an insufficient published tail escalates instead of retaining forever",
            AVPlayerMidPlaybackRecoveryPolicy.action(
                evidence: evidence(
                    surfaceStallElapsedSeconds: deadline,
                    publishedAheadSeconds: 0),
                replacementAlreadyUsed: false) == .terminal(.sustainedSurfaceStall))
        check(
            "a spent replacement budget escalates instead of restarting repeatedly",
            AVPlayerMidPlaybackRecoveryPolicy.action(
                evidence: evidence(surfaceStallElapsedSeconds: deadline),
                replacementAlreadyUsed: true) == .terminal(.sustainedSurfaceStall))
        check(
            "producer movement remains an ordinary rebuffer retain even at the escalation edge",
            AVPlayerMidPlaybackRecoveryPolicy.action(
                evidence: evidence(
                    producerProgressed: true,
                    surfaceStallElapsedSeconds: deadline),
                replacementAlreadyUsed: true) == .retain(.producerProgress))
    }

    private static func hardStallProgressResetsEscalationOrigin() {
        let deadline = AVPlayerMidPlaybackRecoveryPolicy.sustainedSurfaceStallEscalationSeconds
        var timer = AVPlayerMidPlaybackRecoveryPolicy.HardStallTimer()
        check("hard-stall timer starts at the first frozen no-progress receipt",
              timer.elapsed(generation: generation, hardStallObserved: true, now: 0) == 0)
        check("hard-stall timer measures uninterrupted no-progress evidence",
              timer.elapsed(generation: generation, hardStallObserved: true, now: 59) == 59)
        check("producer/input/playlist progress at t=59 clears the escalation origin",
              timer.elapsed(generation: generation, hardStallObserved: false, now: 59) == 0)
        check("a new freeze at t=120 receives a fresh hard-stall origin",
              timer.elapsed(generation: generation, hardStallObserved: true, now: 120) == 0)
        check("the post-progress freeze cannot escalate before a fresh full window",
              timer.elapsed(generation: generation, hardStallObserved: true, now: 120 + deadline - 0.001)
                < deadline)
        check("only uninterrupted hard-stall evidence reaches the new escalation edge",
              timer.elapsed(generation: generation, hardStallObserved: true, now: 120 + deadline) == deadline)
    }

    private static func newGenerationAndTimeBasedStableProgressResetBudget() {
        var budget = AVPlayerMidPlaybackRecoveryPolicy.RecoveryBudget()
        budget.recordReplacement(for: generation)
        check("replacement records a spent generation budget", budget.replacementUsed)
        budget.reset(for: generation + 1)
        check("a new remux mount owns a fresh recovery budget", !budget.replacementUsed)

        budget.recordReplacement(for: generation + 1)
        budget.reset(for: generation + 1)
        check("a fresh AVPlayer item on the same mount cannot reopen a spent replacement budget", budget.replacementUsed)
        _ = budget.recordMediaPosition(0, mountIdentity: generation + 1, now: 0)
        for position in 1...10 {
            _ = budget.recordMediaPosition(Double(position), mountIdentity: generation + 1,
                                           now: Double(position) * 0.25)
        }
        check("ten fast observer callbacks do not manufacture one minute of stable progress", budget.replacementUsed)
        _ = budget.recordMediaPosition(11, mountIdentity: generation + 1,
                                       now: 0.25 + AVPlayerMidPlaybackRecoveryPolicy.RecoveryBudget.sustainedProgressSecondsToReset)
        check("one monotonic minute of real media progress reopens one recovery budget", !budget.replacementUsed)

        budget.recordReplacement(for: generation + 1)
        _ = budget.recordMediaPosition(20, mountIdentity: generation + 1, now: 100)
        _ = budget.recordMediaPosition(21, mountIdentity: generation + 1, now: 101)
        _ = budget.recordMediaPosition(21, mountIdentity: generation + 1, now: 160)
        check("a frozen clock breaks the stable-progress interval instead of renewing the budget", budget.replacementUsed)
    }

    private static func staleOwnershipIsFenced() {
        check(
            "a stale caller generation cannot replace the current item",
            AVPlayerMidPlaybackRecoveryPolicy.action(
                evidence: evidence(ownershipMatches: false),
                replacementAlreadyUsed: false) == .retain(.staleOwnership))
    }
}

private extension AVPlayerMidPlaybackRecoveryPolicy.Evidence {
    func withLocalRemux(_ isLocalRemux: Bool) -> Self {
        .init(
            generation: generation,
            ownershipMatches: ownershipMatches,
            playbackRequested: playbackRequested,
            isLocalRemux: isLocalRemux,
            hasPreviousProgressSample: hasPreviousProgressSample,
            producerProgressed: producerProgressed,
            inputOpenInFlight: inputOpenInFlight,
            playlistProgressed: playlistProgressed,
            surfaceStalled: surfaceStalled,
            surfaceStallElapsedSeconds: surfaceStallElapsedSeconds,
            publishedAheadSeconds: publishedAheadSeconds,
            terminalProof: terminalProof)
    }
}

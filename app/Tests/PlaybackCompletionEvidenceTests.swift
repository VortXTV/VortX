import Foundation

// Compile with SourcesShared/DiagnosticPlaybackIntegrityPolicy.swift; execute from the repository root.
@main
private enum PlaybackCompletionEvidenceTests {
    nonisolated(unsafe) private static var checks = 0
    private static func expect(_ result: Bool, _ label: String) {
        precondition(result, label)
        checks += 1
    }

    static func main() throws {
        typealias Evidence = PlaybackCompletionEvidence<Int>
        var evidence = Evidence()
        evidence.begin(owner: 4, mountGeneration: 1)
        evidence.recordDuration(1_320, owner: 4)
        evidence.recordPosition(0.4, owner: 4)
        expect(evidence.consumeEOF(owner: 4, isLive: false, isTrailer: false)
               == .premature(position: 0.4, duration: 1_320), "first-frame EOF cannot complete E4")
        expect(evidence.consumeEOF(owner: 4, isLive: false, isTrailer: false) == .ignore,
               "duplicate EOF cannot spend recovery budget twice")
        evidence.begin(owner: 4, mountGeneration: 1)
        expect(evidence.consumeEOF(owner: 4, isLive: false, isTrailer: false) == .ignore,
               "same item callback cannot reset its terminal latch")

        // AVPlayer deliberately reuses a logical request token on physical item recovery.
        evidence.begin(owner: 4, mountGeneration: 2)
        evidence.recordDuration(1_320, owner: 4)
        evidence.recordPosition(1_319, owner: 4)
        expect(evidence.consumeEOF(owner: 4, isLive: false, isTrailer: false) == .allowCompletion,
               "recovered same-token item can genuinely finish")
        evidence.begin(owner: 4, mountGeneration: 3)
        expect(evidence.consumeEOF(owner: 4, isLive: false, isTrailer: false) == .allowCompletion,
               "new physical item cannot inherit old position or duration")
        evidence.recordPosition(600, owner: 4)
        evidence.recordDuration(1_320, owner: 4)
        expect(evidence.consumeEOF(owner: 4, isLive: false, isTrailer: false)
               == .premature(position: 600, duration: 1_320), "recovered mount has its own early-EOF budget")

        // libmpv assigns a fresh token even for a same-source reload.
        evidence.begin(owner: 5, mountGeneration: 0)
        evidence.recordPosition(1_319, owner: 4)
        evidence.recordDuration(1_320, owner: 4)
        expect(evidence.consumeEOF(owner: 4, isLive: false, isTrailer: false) == .ignore,
               "retired load cannot complete the incoming episode")
        expect(evidence.consumeEOF(owner: 5, isLive: false, isTrailer: false) == .allowCompletion,
               "stale telemetry is not evidence for the incoming episode")
        evidence.recordDuration(1_320, owner: 5)
        evidence.recordPosition(1_310, owner: 5)
        expect(evidence.consumeEOF(owner: 5, isLive: false, isTrailer: false) == .allowCompletion,
               "small final tail remains a normal completion")
        evidence.recordPosition(600, owner: 5)
        evidence.recordDuration(0, owner: 5)
        evidence.recordDuration(.nan, owner: 5)
        evidence.recordPosition(.infinity, owner: 5)
        expect(evidence.consumeEOF(owner: 5, isLive: false, isTrailer: false)
               == .premature(position: 600, duration: 1_320),
               "real backward seek replaces prior tail; invalid retirement duration cannot erase evidence")

        for trailer in [false, true] {
            var special = Evidence()
            special.begin(owner: 1, mountGeneration: 0)
            special.recordDuration(600, owner: 1)
            special.recordPosition(1, owner: 1)
            expect(special.consumeEOF(owner: 1, isLive: true, isTrailer: trailer) == .allowCompletion,
                   "live reconnect stays independent of finite trailer recovery")
        }
        // A full trailer can drain the last buffered packet cleanly before the file ends.
        // The duration clear arrives as the decoder retires. No stale EOF can spend another retry.
        var full = Evidence()
        full.begin(owner: 21, mountGeneration: 0)
        full.recordDuration(97.931, owner: 21)
        full.recordPosition(60.25, owner: 21)
        full.recordDuration(0, owner: 21)
        expect(full.consumeEOF(owner: 21, isLive: false, isTrailer: true)
               == .premature(position: 60.25, duration: 97.931), "a half-played full trailer must recover")
        expect(full.consumeEOF(owner: 21, isLive: false, isTrailer: true) == .ignore,
               "repeated EOF must not reload the trailer twice")
        full.begin(owner: 22, mountGeneration: 0)
        full.recordPosition(60.5, owner: 22)
        expect(full.consumeEOF(owner: 21, isLive: false, isTrailer: true) == .ignore,
               "a stale EOF must not dismiss the resumed trailer")
        expect(full.consumeEOF(owner: 22, isLive: false, isTrailer: true) == .allowCompletion,
               "a new trailer with unknown duration does not inherit the last duration")
        full.recordDuration(97.931, owner: 22)
        full.recordPosition(97.2, owner: 22)
        expect(full.consumeEOF(owner: 22, isLive: false, isTrailer: true) == .allowCompletion,
               "a genuine trailer end never retries")
        full.begin(owner: 23, mountGeneration: 0)
        full.recordDuration(400, owner: 23)
        full.recordPosition(397, owner: 23)
        expect(full.consumeEOF(owner: 23, isLive: false, isTrailer: true)
               == .premature(position: 397, duration: 400), "a long trailer uses only the decoder tail tolerance")
        for duration in [10.0, 100.0, 1_320.0, 10_000.0] {
            let tolerance = min(30, max(2, duration * 0.01))
            var boundary = Evidence()
            boundary.begin(owner: 1, mountGeneration: 0)
            boundary.recordDuration(duration, owner: 1)
            boundary.recordPosition(duration - tolerance, owner: 1)
            expect(boundary.consumeEOF(owner: 1, isLive: false, isTrailer: false) == .allowCompletion,
                   "tail boundary remains playable at duration \(duration)")
            boundary.recordPosition(duration - tolerance - 1, owner: 1)
            expect(boundary.consumeEOF(owner: 1, isLive: false, isTrailer: false)
                   == .premature(position: duration - tolerance - 1, duration: duration),
                   "known premature end outside tolerance is rejected at duration \(duration)")
        }

        // An EOF signal in the normal 1% tail can arrive before an upcoming story.
        for end in [1_498.0, .infinity] {
            var guarded = Evidence()
            guarded.begin(owner: 7, mountGeneration: 0)
            guarded.recordDuration(1_500, owner: 7)
            guarded.recordPosition(1_490, owner: 7)
            expect(guarded.consumeEOF(owner: 7, isLive: false, isTrailer: false, protectedUntil: end)
                   == .premature(position: 1_490, duration: 1_500), "a short source cannot complete before the last scene")
            expect(guarded.consumeEOF(owner: 7, isLive: false, isTrailer: false, protectedUntil: end) == .ignore,
                   "an early EOF is consumed only once")
            guarded.begin(owner: 7, mountGeneration: 1)
            guarded.recordDuration(1_500, owner: 7)
            guarded.recordPosition(1_499.5, owner: 7)
            expect(guarded.consumeEOF(owner: 7, isLive: false, isTrailer: false, protectedUntil: end) == .allowCompletion,
                   "a genuine terminal receipt can follow an open-ended story")
        }
        var noFrame = Evidence()
        noFrame.begin(owner: 7, mountGeneration: 1)
        noFrame.recordDuration(1_500, owner: 7)
        expect(noFrame.consumeEOF(owner: 7, isLive: false, isTrailer: false, protectedUntil: .infinity)
               == .premature(position: 0, duration: 1_500), "an unwitnessed end cannot consume the protected tail")
        var after = Evidence()
        after.begin(owner: 9, mountGeneration: 0)
        after.recordDuration(1_500, owner: 9)
        after.recordPosition(1_490, owner: 9)
        expect(after.consumeEOF(owner: 9, isLive: false, isTrailer: false, protectedUntil: 1_490) == .allowCompletion,
               "after a known scene the normal tail still applies")

        func canWrite(_ duration: Double?, expected: Double? = nil, online: Bool = true) -> Bool {
            ShortTitlePlaybackPolicy.allowsAutomaticHistory(
                durationSeconds: duration, expectedRuntimeSeconds: expected, isOnlineTitle: online
            )
        }
        let errorClipDuration = 30.016
        expect(!canWrite(errorClipDuration), "unverified 30-second online file cannot change title history")
        expect(!canWrite(errorClipDuration, expected: 5_400),
               "a feature's catalog runtime cannot corroborate the short source")
        expect(!canWrite(errorClipDuration, expected: 1), "a much shorter catalog runtime is not matching evidence")
        expect(canWrite(errorClipDuration, expected: 30), "matching genuine online short can be watched")
        expect(canWrite(errorClipDuration, expected: 60), "minute-rounded short metadata remains usable")
        expect(!canWrite(errorClipDuration, expected: .nan), "nonfinite catalog runtime is not evidence")
        expect(canWrite(5_400), "ordinary title history can use settled decoder duration")
        expect(canWrite(errorClipDuration, online: false), "a local short remains eligible")
        for duration in [nil, 0, -1, .infinity, .nan] as [Double?] {
            expect(!canWrite(duration), "online source history waits for a valid observed duration")
        }

        var shortSource = Evidence()
        shortSource.begin(owner: 1, mountGeneration: 0)
        shortSource.recordDuration(5_400, owner: 1)
        shortSource.begin(owner: 2, mountGeneration: 0)
        shortSource.recordDuration(5_400, owner: 1)
        expect(!canWrite(shortSource.observedDuration(owner: 2)), "a source swap cannot inherit an old runtime")
        shortSource.recordDuration(errorClipDuration, owner: 2)
        shortSource.recordPosition(29.9, owner: 2)
        expect(shortSource.consumeEOF(owner: 2, isLive: false, isTrailer: false) == .allowCompletion,
               "the MP4 ends normally at the decoder")
        expect(!canWrite(shortSource.observedDuration(owner: 2)),
               "both 90% progress and clean EOF must use separate title-history admission")
        expect(shortSource.observedDuration(owner: 1) == nil, "stale callbacks cannot read the new source's duration")
        expect(shortSource.observedDuration(owner: 2, mountGeneration: 1) == nil,
               "an active replacement cannot read advertised runtime before its first callback")
        shortSource.begin(owner: 2, mountGeneration: 1)
        expect(shortSource.observedDuration(owner: 2) == nil, "a replaced AV item clears the predecessor duration")
        shortSource.recordDuration(5_400, owner: 2)
        expect(canWrite(shortSource.observedDuration(owner: 2)), "a replacement full stream regains title history")

        // Instant binge keeps the playing file open at its end (keep-open=always), so mpv sends no END_FILE for
        // it. When no frame is left on screen there (a skip landed past what a truncated source can still serve),
        // mpv seeks to the end by itself and time-pos reads the duration (scripts/test-mpv-prefetch-handoff.sh,
        // truncated-skip-end). Replay that event order through the controller's seek settlement and its rule.
        typealias KeptOpen = MPVKeptOpenPositionPolicy
        func keptOpenEnd(keptOpen: Bool, skipTarget: Double, mpvSeeksToEnd: Bool,
                         settlesFirst: Bool = false, lastPlayed: Double = 2_580) -> Evidence.Decision {
            var settlement = MPVSeekSettlementPolicy<Int>()
            var completion = Evidence()
            settlement.reset(owner: 9)
            completion.begin(owner: 9, mountGeneration: 0)
            completion.recordDuration(2_700, owner: 9)
            func sample(_ seconds: Double, seeking: Bool, eof: Bool) {
                let raw = settlement.evidence(owner: 9, seeking: seeking, eofReached: eof)
                guard KeptOpen.delivers(keptOpen: keptOpen, evidence: raw,
                                        lastCommandGeneration: settlement.lastAcceptedCommandGeneration,
                                        position: seconds, duration: 2_700) else { return }
                completion.recordPosition(seconds, owner: 9, transportSettled: raw.settled && raw.attributed)
            }
            sample(lastPlayed, seeking: false, eof: false)
            if skipTarget.isFinite {
                guard let skip = settlement.beginIssue(owner: 9, seeking: false) else { return .ignore }
                settlement.completeIssue(skip, accepted: true)
                settlement.observeSeek(owner: 9)
                sample(skipTarget, seeking: true, eof: false)
                settlement.observeRestart(owner: 9, seeking: false, eofReached: false)
            }
            if mpvSeeksToEnd {
                settlement.observeSeek(owner: 9)
                if settlesFirst {
                    // mpv resumed from its cache in the same instant: the restart and the sample read as settled.
                    settlement.observeRestart(owner: 9, seeking: false, eofReached: false)
                    sample(2_700, seeking: false, eof: false)
                } else {
                    sample(2_700, seeking: true, eof: true)
                }
            } else {
                sample(lastPlayed + 0.4, seeking: false, eof: true)
            }
            return completion.consumeEOF(owner: 9, isLive: false, isTrailer: false)
        }
        expect(keptOpenEnd(keptOpen: true, skipTarget: 2_610, mpvSeeksToEnd: true)
               == .premature(position: 2_610, duration: 2_700),
               "mpv's own seek to the end of a kept-open file is no position: the skip past the cut stays premature")
        expect(keptOpenEnd(keptOpen: true, skipTarget: 2_610, mpvSeeksToEnd: true, settlesFirst: true)
               == .premature(position: 2_610, duration: 2_700),
               "mpv's own seek to the end stays no position when it already looks settled as its sample is read")
        expect(keptOpenEnd(keptOpen: false, skipTarget: 2_610, mpvSeeksToEnd: true) == .allowCompletion,
               "the same samples delivered unfiltered would read as a finished episode (the rule is load-bearing)")
        expect(keptOpenEnd(keptOpen: true, skipTarget: .nan, mpvSeeksToEnd: true)
               == .premature(position: 2_580, duration: 2_700),
               "an end with no frame on screen and no skip keeps the last played position")
        expect(keptOpenEnd(keptOpen: true, skipTarget: .nan, mpvSeeksToEnd: false, lastPlayed: 2_699)
               == .allowCompletion, "a kept-open file that plays to its end still completes")
        expect(keptOpenEnd(keptOpen: true, skipTarget: 2_695, mpvSeeksToEnd: true) == .allowCompletion,
               "the viewer's own skip to the end still completes, exactly as without the prefetch")
        expect(keptOpenEnd(keptOpen: true, skipTarget: .nan, mpvSeeksToEnd: false, lastPlayed: 1_200)
               == .premature(position: 1_200, duration: 2_700),
               "a truncated file that plays out to its cut is premature with or without the prefetch")
        var keptOpenRule = MPVSeekSettlementPolicy<Int>()
        keptOpenRule.reset(owner: 3)
        let unsettled = keptOpenRule.evidence(owner: 3, seeking: true, eofReached: true)
        let settled = keptOpenRule.evidence(owner: 3, seeking: false, eofReached: false)
        func delivers(_ keptOpen: Bool, _ evidence: MPVSeekSettlementEvidence, command: UInt64? = nil,
                      at position: Double = 1_000, of duration: Double? = 2_700) -> Bool {
            KeptOpen.delivers(keptOpen: keptOpen, evidence: evidence, lastCommandGeneration: command,
                              position: position, duration: duration)
        }
        expect(!delivers(true, unsettled), "an unsettled sample from no app seek is dropped while the file is kept open")
        expect(delivers(false, unsettled) && delivers(false, settled, at: 2_700),
               "without keep-open every sample is delivered as before")
        expect(delivers(true, settled), "settled playback is delivered while kept open")
        expect(!delivers(true, settled, at: 2_700) && !delivers(true, settled, at: 2_699.6),
               "a settled-looking sample at the end from no app seek is dropped while kept open")
        expect(delivers(true, settled, at: 2_699.4), "playback just short of the end window is delivered")
        expect(delivers(true, settled, at: 2_700, of: nil) && delivers(true, settled, at: 2_700, of: .nan)
               && delivers(true, settled, at: 2_700, of: 0), "with no known duration settled playback is delivered")
        expect(delivers(true, unsettled, command: unsettled.generation, at: 2_700),
               "the app's own seek target is delivered while kept open, the end included")
        expect(KeptOpen.endWindowSeconds < min(30, max(2, 1 * 0.01)),
               "the end window stays inside the guard's smallest tail tolerance")

        let root = FileManager.default.currentDirectoryPath
        for path in ["app/Sources/PlayerScreen.swift", "app/SourcesTV/TVPlayerView.swift"] {
            let source = try String(contentsOfFile: root + "/" + path, encoding: .utf8)
            let handler = source.components(separatedBy: "private func handleProperty(")[1]
            expect(handler.range(of: "completionEvidence.begin(owner: loadToken,")!.lowerBound
                   < handler.range(of: "beginAssetSanityAttemptIfNeeded(")!.lowerBound,
                   "mount-generation reset is not behind logical-token sanity gate: \(path)")
            expect(handler.contains("as? AVPlayerEngineController)?.currentItemGeneration ?? 0"),
                   "evidence uses exact AV item generation: \(path)")
            let eof = handler.components(separatedBy: "case MPVProperty.endFileEof:")[1]
            // The whole guard, its early return included: one that falls through still completes the episode.
            let guardReturns = eof.range(of: "if let loadToken, rejectPrematureEOFIfNeeded(loadToken: loadToken,\n"
                                         + "                seekEOF: data as? SeekEOFRecoveryExhaustion) { return }")
            expect(guardReturns.map { $0.lowerBound < eof.range(of: "terminalAction(")!.lowerBound } ?? false,
                   "early EOF guard returns before completion ownership/side effects: \(path)")
            let rejection = source.components(separatedBy: "private func rejectPrematureEOFIfNeeded(")[1]
                .components(separatedBy: "private func handleMidPlayFailure(")[0]
            expect(rejection.contains("protectedUntil: skipTimeline.terminalBoundary(pending: skipTimingPending)") &&
                   source.contains("SkipTimeline(segments: [], protectedUntil: skipTimeline.protectedUntil)") &&
                   source.contains("invalidateSkipLookup(retiringSource: true)"),
                   "terminal scene guard survives a duration clear but cannot follow a source change: \(path)")
            let retire = source.components(separatedBy: "private func retireUnusableSkipLookupDuration(")[1]
                .components(separatedBy: "private func fetchSkipTimestamps(")[0]
            let freeze = retire.range(of: "skipTimeline = skipTimeline.retiringDuration(pending: skipTimingPending)")
            expect(freeze.map { $0.lowerBound < retire.range(of: "invalidateSkipLookup()")!.lowerBound } ?? false,
                   "a final duration clear must freeze the hold before cancelling the refresh: \(path)")
            expect(rejection.contains("kind: .error") && rejection.contains("resumeOverride: position")
                   && !rejection.contains("suppressedResumeFloor") && !rejection.contains("markWatched"),
                   "early EOF uses error ownership and raw position, never a watched action: \(path)")
        }
        print("PlaybackCompletionEvidenceTests: \(checks) checks passed")
    }
}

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
        // On some engines a direct jump to the end delivers EOF without a final time sample.
        func jump(_ reason: String = "relative", _ target: Double = 3300) -> Evidence {
            var result = Evidence()
            result.begin(owner: 11, mountGeneration: 1)
            result.recordDuration(3300, owner: 11)
            result.recordPosition(45, owner: 11, at: 2)
            result.noteSeek(to: target, reason: reason, owner: 11, at: 3)
            return result
        }
        func handoff(_ value: inout Evidence, at now: Double = 4) -> Bool {
            value.takeEndSeek(owner: 11, protectedUntil: 0, now: now)
        }
        for (reason, target) in [("relative", 3299.0), ("scrub", 3295.0), ("skip", 3300.0),
                                 ("system-seek", 3300.0), ("skip-credits", 3300.0),
                                 ("chapter", 3300.0), ("automatic-credits", 3300.0)] {
            var issued = jump(reason, target)
            expect(issued.settledProgress(owner: 11)?.position == 45, "a command is not watched time")
            expect(issued.holdsEndSeekProgress(owner: 11) && !issued.holdsEndSeekProgress(owner: 12),
                   "the optimistic end position never belongs to another load")
            expect(!issued.takeEndSeek(owner: 12, protectedUntil: 0, now: 4), "another load cannot claim the seek")
            issued.recordPosition(target, owner: 11, transportSettled: false, at: 3.1)
            expect(handoff(&issued) && !handoff(&issued), "one handoff on real EOF for \(reason)")
            expect(issued.holdsEndSeekProgress(owner: 11), "the outgoing progress flush cannot save a requested end position")
            issued.recordPosition(target, owner: 11, at: 4.1)
            expect(issued.holdsEndSeekProgress(owner: 11), "a late outgoing clock cannot undo a navigation-only handoff")
            expect(issued.consumeEOF(owner: 11, isLive: false, isTrailer: false) == .ignore,
                   "no second chance to write completion after \(reason)")
        }
        var remountedAfterCredits = jump("automatic-credits")
        expect(handoff(&remountedAfterCredits), "credits skip without a final sample can hand off")
        remountedAfterCredits.begin(owner: 11, mountGeneration: 2)
        expect(!remountedAfterCredits.holdsEndSeekProgress(owner: 11), "a replacement AVPlayer item can save progress")
        var chapterLanding = jump("chapter")
        chapterLanding.recordPosition(3299, owner: 11)
        expect(!chapterLanding.holdsEndSeekProgress(owner: 11), "an actual landing retires the progress hold")
        var cancelled = jump("scrub")
        cancelled.noteSeek(to: 0, reason: "restart", owner: 11)
        expect(!cancelled.holdsEndSeekProgress(owner: 11) && !handoff(&cancelled), "a new command cancels the end handoff")
        for reason in ["automatic-skip", "personal-scene", "resume", "watch-party-sync", "editor-end"] {
            var other = jump(reason)
            expect(!handoff(&other), "only an explicit jump to the end can stand in for a missing sample")
        }
        for reason in ["skip", "automatic-credits", "chapter"] {
            var mid = jump(reason, 3225)
            expect(!handoff(&mid), "an earlier \(reason) cannot turn a truncated file into a handoff")
        }
        var back = jump()
        back.noteSeek(to: 0, reason: "relative", owner: 11, at: 3.5)
        expect(!handoff(&back), "a rewind retires the jump")
        back.recordPosition(3299, owner: 11)
        expect(back.consumeEOF(owner: 11, isLive: false, isTrailer: false) == .allowCompletion,
               "rewinding never forbids the eventual end")
        // A remote file can buffer at the end without sending another settled position.
        for elapsed in [12.0, 30, 60] {
            var delayed = jump("scrub", 3295)
            delayed.recordPosition(3295, owner: 11, transportSettled: false, at: 3.25)
            expect(handoff(&delayed, at: 3 + elapsed), "allow a delayed end for this scrub")
            expect(!handoff(&delayed, at: 3 + elapsed), "one handoff per ending after buffering")
            expect(delayed.consumeEOF(owner: 11, isLive: false, isTrailer: false) == .ignore,
                   "a slow jump does not also earn completion credit")
        }
        // Without a next episode nobody claims the jump. The end is still a finish, once.
        for reason in ["relative", "scrub", "skip", "chapter", "automatic-credits"] {
            var film = jump(reason)
            expect(film.consumeEOF(owner: 11, isLive: false, isTrailer: false, at: 4) == .allowCompletion,
                   "a film that ends right after \(reason) finished")
            expect(film.holdsEndSeekProgress(owner: 11), "an unanswered jump cannot write position on exit")
            expect(film.consumeEOF(owner: 11, isLive: false, isTrailer: false, at: 5) == .ignore,
                   "the same film end cannot close or complete twice")
        }
        var optimisticFilm = jump("chapter")
        optimisticFilm.recordPosition(3300, owner: 11, transportSettled: false, at: 3.1)
        expect(optimisticFilm.consumeEOF(owner: 11, isLive: false, isTrailer: false, at: 4) == .allowCompletion,
               "optimistic end before a landing can exit cleanly")
        optimisticFilm.recordPosition(3300, owner: 11, at: 4.1)
        expect(optimisticFilm.holdsEndSeekProgress(owner: 11), "late position cannot credit a movie after exit")
        expect(optimisticFilm.consumeEOF(owner: 11, isLive: false, isTrailer: false, at: 5) == .ignore,
               "optimistic end exits once")
        for mode in ["expired", "trailer", "exhausted", "protected"] {
            // Only the app's own skip answers to a protected scene.
            var optimistic = jump(mode == "protected" ? "automatic-credits" : "chapter")
            optimistic.recordPosition(3300, owner: 11, transportSettled: false, at: 3.1)
            expect(optimistic.consumeEOF(owner: 11, isLive: false, isTrailer: mode == "trailer",
                                         protectedUntil: mode == "protected" ? .infinity : 0,
                                         decoderEOF: mode != "exhausted", at: mode == "expired" ? 100 : 4)
                   == .premature(position: 45, duration: 3300), "ignore the requested position after \(mode)")
        }
        var failedSeek = jump()
        expect(failedSeek.consumeEOF(owner: 11, isLive: false, isTrailer: false, decoderEOF: false, at: 4)
               == .premature(position: 45, duration: 3300), "a seek recovery failure is not a decoder end")
        var trailerJump = jump()
        expect(trailerJump.consumeEOF(owner: 11, isLive: false, isTrailer: true, at: 4)
               == .premature(position: 45, duration: 3300), "a truncated trailer still needs recovery")
        for (label, change) in [
            ("a jump long ago", { (_: inout Evidence) in }),
            ("a rewind", { $0.noteSeek(to: 0, reason: "relative", owner: 11, at: 4) }),
            ("a landing elsewhere", { $0.recordPosition(1800, owner: 11, at: 4) }),
            ("a new runtime", { $0.recordDuration(3600, owner: 11) })
        ] as [(String, (inout Evidence) -> Void)] {
            var film = jump(); change(&film)
            expect(film.consumeEOF(owner: 11, isLive: false, isTrailer: false, at: label == "a jump long ago" ? 64 : 5) != .allowCompletion,
                   "\(label) leaves a cut file a source failure")
        }
        var guarded = jump("automatic-credits")
        expect(guarded.consumeEOF(owner: 11, isLive: false, isTrailer: false, protectedUntil: .infinity, at: 4) != .allowCompletion,
               "the app never skips a protected scene by itself")
        // Skip times still loading or a scene without a known end cannot overrule the viewer.
        for reason in ["relative", "scrub", "system-seek", "skip", "skip-credits", "chapter"] {
            var next = jump(reason), film = jump(reason)
            expect(next.takeEndSeek(owner: 11, protectedUntil: .infinity, now: 4), "\(reason) to the end still starts Next")
            expect(film.consumeEOF(owner: 11, isLive: false, isTrailer: false, protectedUntil: .infinity, at: 4) == .allowCompletion,
                   "\(reason) to the end still ends a film")
            expect(next.holdsEndSeekProgress(owner: 11) && film.holdsEndSeekProgress(owner: 11),
                   "\(reason) past an unknown scene is no watch receipt")
        }
        var staleJump = jump()
        expect(!handoff(&staleJump, at: 64), "an old seek cannot excuse a later source failure")
        var delayedFailure = jump()
        delayedFailure.recordPosition(1800, owner: 11, at: 5)
        expect(!handoff(&delayedFailure, at: 16), "a different landing rules out a delayed handoff")
        var reversed = jump()
        reversed.noteSeek(to: 0, reason: "relative", owner: 11, at: 5)
        expect(!handoff(&reversed, at: 32), "a rewind cancels a jump even if its EOF arrives late")
        var otherMount = jump()
        otherMount.begin(owner: 11, mountGeneration: 2)
        otherMount.recordDuration(3300, owner: 11)
        expect(!handoff(&otherMount), "an item replacement retires the jump even with the same runtime")
        var failedJump = jump()
        failedJump.recordPosition(50, owner: 11)
        expect(!handoff(&failedJump), "a landing elsewhere is authoritative")
        var landed = jump()
        landed.recordPosition(3300, owner: 11)
        expect(!handoff(&landed) && landed.consumeEOF(owner: 11, isLive: false, isTrailer: false) == .allowCompletion,
               "a real landing still uses ordinary completion")
        var pending = jump("automatic-credits")
        expect(!pending.takeEndSeek(owner: 11, protectedUntil: .infinity, now: 4),
               "never infer the end of a protected scene")
        var changedDuration = jump()
        changedDuration.recordDuration(3600, owner: 11)
        expect(!handoff(&changedDuration), "runtime correction supersedes an old boundary")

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

        // Bedroom Fix 5, a clean END_FILE after uninterrupted playback with 24.192 s
        // of the advertised runtime remaining. Advance to a proven successor at most once.
        func ending(length: Double = 1723.723, position: Double = 1699.531, samples: Int = 25) -> Evidence {
            var e = Evidence()
            e.begin(owner: 31, mountGeneration: 1)
            e.recordDuration(length, owner: 31)
            for i in (0..<samples).reversed() {
                let offset = 0.25 * Double(i)
                e.recordPosition(position - offset, owner: 31, at: 100 - offset)
            }
            return e
        }
        func claim(_ e: inout Evidence, _ now: Double = 100.1, _ tail: Bool = true,
                   until limit: Double = 0, owner: Int = 31) -> Bool {
            e.takeClosingEpisode(owner: owner, protectedUntil: limit, fileTail: tail, now: now)
        }
        var late = ending()
        expect(!claim(&late, owner: 32) && !claim(&late, 100.1, false)
               && !claim(&late, until: 1710) && !claim(&late, until: .infinity),
               "stale owner, remaining media, final scene and pending skip data all prevent advance")
        expect(claim(&late) && !claim(&late)
               && late.consumeEOF(owner: 31, isLive: false, isTrailer: false) == .ignore,
               "play a successor once without treating a short file as a completed episode")
        var noBytes = ending()
        expect(!claim(&noBytes, 100.1, false), "no extra tail allowance without confirmed final bytes")
        for var noMotion in [ending(samples: 1), ending(samples: 2), ending(position: 1690),
                             ending(length: 300, position: 295), ending(length: 900, position: 881)] {
            expect(!claim(&noMotion), "a selected seek time, short content or earlier end is insufficient")
        }
        var expired = ending()
        expect(!claim(&expired, 103), "a stalled frame is not a natural late end")
        expired.recordPosition(1700.5, owner: 31, transportSettled: false, at: 100.3)
        expect(!claim(&expired, 100.4), "no optimistic or unsettled seek")
        var moved = ending()
        moved.recordPosition(1706.1, owner: 31, at: 100.1)
        expect(!claim(&moved, 100.2), "a large jump cannot grant advance")
        var terminal = ending(position: 1720)
        expect(!claim(&terminal) && terminal.consumeEOF(owner: 31, isLive: false, isTrailer: false) == .allowCompletion,
               "an ordinary end must still run the existing completion logic")
        var remounted = ending()
        remounted.begin(owner: 31, mountGeneration: 2)
        remounted.recordDuration(1723.723, owner: 31)
        remounted.recordPosition(1699.531, owner: 31, at: 100)
        expect(!claim(&remounted), "replacing the physical item erases motion")
        var invalidated = ending()
        invalidated.invalidateSettledPosition(owner: 31)
        expect(!claim(&invalidated), "an invalidated transport cannot claim the end")
        var bytes = EpisodeFileTail<Int>()
        bytes.observeDuration(1723.723, owner: 31)
        expect(!bytes.wantsSample(owner: 31, seconds: 1200, now: 54)
               && bytes.wantsSample(owner: 31, seconds: 1699, now: 100), "sample only the last part of a long file")
        bytes.sample(owner: 31, seconds: 1699, now: 100, position: 2347504593, size: 2347534470, cacheEnd: 1699.7)
        expect(bytes.reached(owner: 31, at: 1699.531, now: 100.4) == true
               && !bytes.wantsSample(owner: 31, seconds: 1699.1, now: 100.3),
               "the near-end demux position corroborates progress without polling on every frame")
        expect(bytes.reached(owner: 31, at: 1699.531, now: 107) == false
               && bytes.reached(owner: 32, at: 1699.531, now: 100.4) == false
               && bytes.reached(owner: 31, at: 1688, now: 100.4) == false, "age, owner and time mismatches drop byte evidence")
        bytes.sample(owner: 31, seconds: 1700, now: 101, position: 2080000000, size: 2347534470, cacheEnd: 1699.7)
        expect(bytes.reached(owner: 31, at: 1700, now: 101.3) == false,
               "a response truncated while the source still has data must recover")

        for (i, sample) in [(999_000, 1704.0), (998_999, 1700.0), (1_000_000, nil), (999_000, 1702.0)].enumerated() {
            let time = 102.0 + Double(i)
            bytes.sample(owner: 31, seconds: 1700, now: time, position: sample.0, size: 1_000_000, cacheEnd: sample.1)
            expect(bytes.reached(owner: 31, at: 1700, now: time) == (i == 3),
                   "require both 99.9 percent read and a known cache end within two seconds")
        }
        bytes.recordFailure(owner: 32)
        expect(bytes.reached(owner: 31, at: 1700, now: 105), "a retired failure cannot close the live gate")
        bytes.recordFailure(owner: 31)
        expect(!bytes.reached(owner: 31, at: 1700, now: 105), "a terminal error must stay a failure")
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

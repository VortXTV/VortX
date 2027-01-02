// Standalone strict-concurrency contract for retained next-episode identity.
//
//   bash scripts/test-prepared-episode-retention.sh
//
// which compiles NextEpisodePreparationWork.swift, the tvOS NextEpisodePreloadPolicy.swift (parity
// reference), PreparedEpisodeRetentionPolicy.swift and this file with strict concurrency.

import Foundation

@main
struct PreparedEpisodeRetentionPolicyTests {
    static func main() {
        var passed = 0
        func expect(_ condition: Bool, _ message: String) {
            if condition {
                passed += 1
                print("PASS  \(message)")
            } else {
                print("FAIL  \(message)")
                exit(1)
            }
        }

        expect(
            PreparedEpisodeRetentionPolicy.ownsCompletion(
                capturedGeneration: 4, currentGeneration: 4,
                capturedOriginEpisodeID: "show:1:1", currentOriginEpisodeID: "show:1:1",
                canceled: false
            ),
            "the exact prepared episode is retained for the unchanged playback generation"
        )
        expect(
            !PreparedEpisodeRetentionPolicy.ownsCompletion(
                capturedGeneration: 4, currentGeneration: 5,
                capturedOriginEpisodeID: "show:1:1", currentOriginEpisodeID: "show:1:1",
                canceled: false
            ),
            "invalidation rejects a late prepared completion"
        )
        expect(
            !PreparedEpisodeRetentionPolicy.ownsCompletion(
                capturedGeneration: 4, currentGeneration: 4,
                capturedOriginEpisodeID: "show:1:1", currentOriginEpisodeID: "show:1:1",
                canceled: true
            ),
            "cancellation rejects a late network completion before it can be retained"
        )
        expect(
            !PreparedEpisodeRetentionPolicy.ownsCompletion(
                capturedGeneration: 4, currentGeneration: 4,
                capturedOriginEpisodeID: "show:1:1", currentOriginEpisodeID: "show:1:2",
                canceled: false
            ),
            "an old episode preparation cannot survive an origin transition"
        )
        expect(
            !PreparedEpisodeRetentionPolicy.admitsPreparedValue(
                requestedEpisodeID: "show:1:2", returnedEpisodeID: "show:1:3",
            ),
            "a different episode cannot enter the retained slot"
        )
        expect(
            PreparedEpisodeRetentionPolicy.consumes(
                requestedEpisodeID: "show:1:2", preparedEpisodeID: "show:1:2"
            ),
            "the transition consumes its exact retained episode"
        )
        expect(
            !PreparedEpisodeRetentionPolicy.consumes(
                requestedEpisodeID: "show:1:3", preparedEpisodeID: "show:1:2"
            ),
            "a manual jump cannot consume another episode's retained value"
        )
        expect(
            PreparedEpisodeRetentionPolicy.sourceIdentityTarget(
                requestedEpisodeID: "show:1:2", preparedEpisodeID: "show:1:2"
            ) == "show:1:2",
            "prepared admission advances failover ownership to the incoming episode"
        )
        expect(
            PreparedEpisodeRetentionPolicy.sourceIdentityTarget(
                requestedEpisodeID: "show:1:2", preparedEpisodeID: "show:1:1"
            ) == nil,
            "a stale prepared value cannot leave failover bound to the outgoing episode"
        )
        expect(
            PreparedEpisodeRetentionPolicy.isPendingReentry(
                requestedEpisodeID: "show:1:2", pendingEpisodeID: "show:1:2",
                pendingIssued: true, pendingTerminal: false, activeLoadMatches: true
            ),
            "an exact live pending reentry preserves the retained slot"
        )
        expect(
            !PreparedEpisodeRetentionPolicy.isPendingReentry(
                requestedEpisodeID: "show:1:3", pendingEpisodeID: "show:1:2",
                pendingIssued: true, pendingTerminal: false, activeLoadMatches: true
            ),
            "a different target may supersede the pending episode and consume its own prepared value"
        )

        var retry = PreparedEpisodeAttemptPolicy()
        let first = retry.evaluate(
            targetEpisodeID: "show:1:2", position: 50, duration: 100, now: 0
        )
        expect(first?.sequence == 1, "halfway playback launches one first preparation")
        expect(
            first?.deadline == NextEpisodePreparationBudget.attemptTimeout,
            "the player attempt owns the absolute preparation deadline"
        )
        let firstRequest = first?.preparationRequest(
            protectedTorrentHash: String(repeating: "a", count: 40)
        )
        expect(
            firstRequest?.episodeID == "show:1:2"
                && firstRequest?.attemptSequence == 1
                && firstRequest?.nearCredits == false
                && firstRequest?.deadline == first?.deadline,
            "the production request carries the exact player attempt identity"
        )
        expect(
            retry.evaluate(targetEpisodeID: "show:1:2", position: 51, duration: 100, now: 1) == nil,
            "ticks cannot duplicate an active preparation"
        )
        expect(
            first.map { retry.complete($0, succeeded: false, now: 1) } == .retryScheduled,
            "an empty first preparation schedules a bounded retry"
        )
        expect(
            retry.evaluate(targetEpisodeID: "show:1:2", position: 60, duration: 100, now: 20) == nil,
            "the retry cannot relaunch on every playback tick"
        )
        let second = retry.evaluate(
            targetEpisodeID: "show:1:2", position: 60, duration: 100, now: 21
        )
        expect(second?.sequence == 2, "the first backoff admits exactly one retry")
        expect(
            second.map { retry.complete($0, succeeded: true, now: 22) } == .ready,
            "a successful retry becomes the retained ready value"
        )
        let rewarmOnly = retry.evaluate(
            targetEpisodeID: "show:1:2", position: 99, duration: 100, now: 500
        )
        expect(
            rewarmOnly?.refreshesReadyValue == true && rewarmOnly?.nearCredits == false,
            "a ready target launches only its one transport re-warm, never another regular preparation"
        )
        expect(
            rewarmOnly.map { retry.complete($0, succeeded: true, now: 501) } == .ready
                && retry.evaluate(targetEpisodeID: "show:1:2", position: 99.5, duration: 100, now: 600) == nil,
            "after its re-warm a ready target stays quiet"
        )

        // A late resume can arrive with less time than the ordinary backoff.
        var late = PreparedEpisodeAttemptPolicy()
        let resumed = late.evaluate(targetEpisodeID: "show:1:2", position: 971, duration: 1_000, now: 0)!
        _ = late.complete(resumed, succeeded: false, now: 12)
        let lastChance = late.evaluate(targetEpisodeID: "show:1:2", position: 984, duration: 1_000, now: 13)
        expect(lastChance?.nearCredits == true && lastChance?.sequence == 2,
               "the final lookup starts before the normal backoff would outlast the episode")
        if let lastChance {
            _ = late.complete(lastChance, succeeded: false, now: 14)
            expect(late.evaluate(targetEpisodeID: "show:1:2", position: 999, duration: 1_000, now: 100) == nil,
                   "an early final attempt cannot rearm ordinary retries")
        }

        var exhausted = PreparedEpisodeAttemptPolicy()
        let exhaustedFirst = exhausted.evaluate(
            targetEpisodeID: "show:1:2", position: 500, duration: 1000, now: 0
        )!
        _ = exhausted.complete(exhaustedFirst, succeeded: false, now: 0)
        let exhaustedSecond = exhausted.evaluate(
            targetEpisodeID: "show:1:2", position: 520, duration: 1000, now: 20
        )!
        _ = exhausted.complete(exhaustedSecond, succeeded: false, now: 20)
        let exhaustedThird = exhausted.evaluate(
            targetEpisodeID: "show:1:2", position: 600, duration: 1000, now: 80
        )!
        expect(
            exhausted.complete(exhaustedThird, succeeded: false, now: 80) == .exhausted,
            "three failed regular attempts exhaust the normal retry budget"
        )
        expect(
            exhausted.evaluate(targetEpisodeID: "show:1:2", position: 700, duration: 1000, now: 200) == nil,
            "an exhausted target stays quiet before credits"
        )
        let credits = exhausted.evaluate(
            targetEpisodeID: "show:1:2", position: 901, duration: 1000, now: 201
        )
        expect(credits?.nearCredits == true, "credits admit one final recovery attempt")
        expect(
            credits.map { exhausted.complete($0, succeeded: false, now: 202) } == .exhausted,
            "a failed credits attempt stays exhausted"
        )
        expect(
            exhausted.evaluate(targetEpisodeID: "show:1:2", position: 950, duration: 1000, now: 400) == nil,
            "credits cannot create an unbounded retry loop"
        )
        expect(
            !PreparedEpisodeAttemptPolicy.shouldRearmAfterSourceSwitch(
                hasPendingAdvance: false, isEpisodePlayback: true,
                position: 399, duration: 1000
            ),
            "a source switch before the preparation gate cannot start preparation"
        )
        expect(
            PreparedEpisodeAttemptPolicy.shouldRearmAfterSourceSwitch(
                hasPendingAdvance: false, isEpisodePlayback: true,
                position: 400, duration: 1000
            ),
            "a source switch after the gate can invalidate and immediately re-arm preparation"
        )
        expect(
            !PreparedEpisodeAttemptPolicy.shouldRearmAfterSourceSwitch(
                hasPendingAdvance: true, isEpisodePlayback: true,
                position: 90, duration: 100
            ),
            "an in-flight episode advance cannot re-arm from the outgoing episode identity"
        )

        // Gate parity with the tvOS preload policy: preparation starts at forty percent (ninety seconds for
        // a durationless stream), and the transport re-warm window is the same final six minutes.
        expect(
            PreparedEpisodeAttemptPolicy.halfwayFraction == NextEpisodePreloadPolicy.halfwayFraction
                && PreparedEpisodeAttemptPolicy.halfwayFraction == 0.4
                && PreparedEpisodeAttemptPolicy.durationlessStartSeconds
                    == NextEpisodePreloadPolicy.durationlessStartSeconds,
            "Mac and iOS start next-episode preparation at the tvOS forty percent gate"
        )
        var gate = PreparedEpisodeAttemptPolicy()
        expect(
            gate.evaluate(targetEpisodeID: "show:1:2", position: 399, duration: 1000, now: 0) == nil,
            "nothing is prepared before forty percent"
        )
        expect(
            gate.evaluate(targetEpisodeID: "show:1:2", position: 400, duration: 1000, now: 1)?.sequence == 1,
            "forty percent launches the first preparation"
        )
        expect(PreparedEpisodeAttemptPolicy.isCommitted(position: 120, duration: 480),
               "short episode selection starts by six minutes remaining")
        var durationlessGate = PreparedEpisodeAttemptPolicy()
        expect(
            durationlessGate.evaluate(targetEpisodeID: "show:1:2", position: 89, duration: 0, now: 0) == nil
                && durationlessGate.evaluate(
                    targetEpisodeID: "show:1:2", position: 90, duration: 0, now: 1
                ) != nil,
            "a durationless stream starts preparation after ninety seconds"
        )
        for (position, duration, eligible, label) in [
            (2_025.0, 2_700.0, false, "75% still too early"),
            (2_339.9, 2_700.0, false, "just before the six minute window"),
            (2_340.0, 2_700.0, true, "six minutes remain"),
            (5.0, 364.0, true, "short episode"),
            (100.0, 100.0, false, "already finished"),
            (0.0, 100.0, false, "unstarted"),
            (600.0, 0.0, false, "unknown time left"),
            (Double.nan, 100.0, false, "an invalid position"),
        ] {
            expect(
                PreparedEpisodeAttemptPolicy.isTransportRewarmEligible(
                    position: position, duration: duration
                ) == eligible,
                "re-warm eligibility \(label) is \(eligible)"
            )
        }

        // The in-flight guard (forensics: a stale generation re-prepared the episode already being advanced
        // to, wasting 19.9 s). During an advance curMeta still names the outgoing episode, so the computed
        // next target is either the episode already loading or derived from stale identity.
        var inFlight = PreparedEpisodeAttemptPolicy()
        inFlight.reset()
        expect(
            inFlight.evaluate(
                targetEpisodeID: "show:2:11", position: 1_390, duration: 1_396.5, now: 1_000,
                advanceInFlightTo: "show:2:11"
            ) == nil,
            "no preparation is admitted for the episode an in-flight advance is already loading"
        )
        expect(
            inFlight.evaluate(
                targetEpisodeID: "show:2:12", position: 1_390, duration: 1_396.5, now: 1_001,
                advanceInFlightTo: "show:2:11"
            ) == nil,
            "no preparation is derived from the outgoing identity while an advance is in flight"
        )
        expect(
            inFlight.activeAttempt == nil && inFlight.regularAttempts == 0,
            "a blocked evaluation spends no attempt budget"
        )
        expect(
            inFlight.evaluate(
                targetEpisodeID: "show:2:12", position: 600, duration: 1_396.5, now: 1_002
            )?.sequence == 1,
            "after the first-frame commit the new episode's successor is admitted"
        )

        // Transport re-warm: one re-resolve of a value prepared early, keeping the old value on failure.
        var rewarm = PreparedEpisodeAttemptPolicy()
        let rewarmFirst = rewarm.evaluate(
            targetEpisodeID: "show:1:2", position: 400, duration: 1_000, now: 0
        )!
        expect(
            rewarm.complete(rewarmFirst, succeeded: true, now: 10) == .ready,
            "the forty percent preparation becomes the ready value"
        )
        expect(
            rewarm.evaluate(targetEpisodeID: "show:1:2", position: 600, duration: 1_000, now: 300) == nil,
            "a ready value stays quiet before the re-warm window"
        )
        let rewarmAttempt = rewarm.evaluate(
            targetEpisodeID: "show:1:2", position: 760, duration: 1_000, now: 500
        )
        expect(
            rewarmAttempt?.refreshesReadyValue == true && rewarmAttempt?.sequence == 2
                && rewarmAttempt?.nearCredits == false,
            "the re-warm window admits one re-resolve of the ready value"
        )
        expect(rewarm.ready, "the previous value stays ready while the re-warm runs")
        expect(
            rewarm.evaluate(targetEpisodeID: "show:1:2", position: 761, duration: 1_000, now: 501) == nil,
            "ticks cannot duplicate an active re-warm"
        )
        expect(
            rewarmAttempt.map { rewarm.complete($0, succeeded: false, now: 520) } == .keptPrevious,
            "a failed re-warm keeps the previously prepared value"
        )
        expect(
            rewarm.ready
                && rewarm.evaluate(targetEpisodeID: "show:1:2", position: 950, duration: 1_000, now: 900) == nil,
            "the re-warm runs once per target"
        )
        var lateRewarm = PreparedEpisodeAttemptPolicy()
        let lateFirst = lateRewarm.evaluate(
            targetEpisodeID: "show:1:2", position: 800, duration: 1_000, now: 0
        )!
        _ = lateRewarm.complete(lateFirst, succeeded: true, now: 5)
        expect(
            lateRewarm.evaluate(targetEpisodeID: "show:1:2", position: 801, duration: 1_000, now: 6) == nil
                && lateRewarm.evaluate(
                    targetEpisodeID: "show:1:2", position: 950, duration: 1_000, now: 300
                ) == nil,
            "a value prepared inside the re-warm window is not resolved a second time"
        )

        // Thirty-minute freshness (forensics: a prepared value was consumed 7 h 26 m stale).
        let preparedAt = Date(timeIntervalSinceReferenceDate: 1_000_000)
        expect(
            PreparedEpisodeAttemptPolicy.preparedValueMaxAge == 30 * 60,
            "prepared values expire after thirty minutes"
        )
        expect(
            PreparedEpisodeAttemptPolicy.preparedValueIsFresh(
                preparedAt: preparedAt, now: preparedAt.addingTimeInterval(29 * 60)
            ),
            "a value prepared 29 minutes ago is fresh"
        )
        expect(
            !PreparedEpisodeAttemptPolicy.preparedValueIsFresh(
                preparedAt: preparedAt, now: preparedAt.addingTimeInterval(31 * 60)
            ),
            "a value prepared 31 minutes ago is stale"
        )
        expect(
            !PreparedEpisodeAttemptPolicy.preparedValueIsFresh(
                preparedAt: preparedAt, now: preparedAt.addingTimeInterval(7 * 3_600 + 26 * 60)
            ),
            "a value prepared 7 h 26 m ago is never consumed"
        )
        expect(
            !PreparedEpisodeAttemptPolicy.preparedValueIsFresh(preparedAt: nil, now: preparedAt),
            "a value with no preparation time cannot vouch for itself"
        )
        expect(
            !PreparedEpisodeAttemptPolicy.preparedValueIsFresh(
                preparedAt: preparedAt, now: preparedAt.addingTimeInterval(-120)
            ),
            "a wall clock that moved backwards cannot vouch for a value"
        )
        func renewSigned(after age: Double, remaining: Double, lifetime: Double) -> Bool {
            PreparedEpisodeAttemptPolicy.needsSignedRenewal(
                preparedAt: preparedAt, now: preparedAt.addingTimeInterval(age),
                position: 1000 - remaining, duration: 1000, sourceExpiry: preparedAt.addingTimeInterval(lifetime))
        }
        expect(!renewSigned(after: 180, remaining: 360, lifetime: 300),
               "a five-minute link would expire again if replaced six minutes out")
        expect(renewSigned(after: 380, remaining: 160, lifetime: 300),
               "refresh the signed selection in time to prepare and sustain playback")
        expect(!renewSigned(after: 25, remaining: 150, lifetime: 350),
               "a signed link that survives the switch and first reads is retained")
        expect(renewSigned(after: 660, remaining: 90, lifetime: 700),
               "a pause can consume the remaining lifetime before the 30 minute age limit")
        expect(!renewSigned(after: 660, remaining: 361, lifetime: 700),
               "a paused selection does not cause media work early")
        expect(renewSigned(after: 60, remaining: 25, lifetime: 70),
               "a very short link gets one late metadata refresh even if buffering is unsafe")
        var signed = PreparedEpisodeAttemptPolicy()
        let initial = signed.evaluate(targetEpisodeID: "show:1:2", position: 1_440, duration: 3_600, now: 0)!
        _ = signed.complete(initial, succeeded: true, now: 5)
        let aged = signed.evaluate(targetEpisodeID: "show:1:2", position: 3_240, duration: 3_600,
                                   now: 1_800, replaceForAdvance: true)!
        _ = signed.complete(aged, succeeded: true, now: 1_810)
        let renewal = signed.evaluate(targetEpisodeID: "show:1:2", position: 3_450, duration: 3_600,
                                   now: 2_010, renewSignedLink: true)
        expect(renewal?.refreshesReadyValue == false && renewal?.nearCredits == true,
               "a signed link issued at the 30-minute age refresh gets one timely renewal")
        if let renewal { _ = signed.complete(renewal, succeeded: true, now: 2_020) }
        expect(signed.evaluate(targetEpisodeID: "show:1:2", position: 3_455, duration: 3_600,
                               now: 2_021, renewSignedLink: true) == nil,
               "a repeated, expiring result cannot launch another signed-link renewal")
        // A viewer can leave a refreshed episode paused long enough for that replacement
        // to expire too. Re-warming the same old link cannot turn it into a fresh selection.
        var paused = PreparedEpisodeAttemptPolicy()
        let early = paused.evaluate(targetEpisodeID: "show:1:2", position: 600, duration: 1_500, now: 0)!
        _ = paused.complete(early, succeeded: true, now: 11)
        for (index, elapsed) in [2_000.0, 4_000.0].enumerated() {
            paused.preparedValueExpired()
            let selection = paused.evaluate(targetEpisodeID: "show:1:2", position: 1_250, duration: 1_500,
                                            now: elapsed, replaceForAdvance: true)
            expect(selection?.refreshesReadyValue == false && selection?.nearCredits == true,
                   "a real pause expiry gets one new selection, including a second long pause")
            if let selection {
                _ = paused.complete(selection, succeeded: index == 0, now: elapsed + 10)
            }
        }
        expect(paused.evaluate(targetEpisodeID: "show:1:2", position: 1_450, duration: 1_500,
                               now: 4_060, replaceForAdvance: true) == nil,
               "an unsuccessful pause replacement does not keep issuing lookups")

        // A source picked 40% into a long episode must still be current when the decoder opens it.
        for minutes in [23, 45, 50, 52, 60, 90] {
            let runtime = Double(minutes * 60)
            let acquired = runtime * 0.4
            let atWindow = preparedAt.addingTimeInterval(runtime - 360 - acquired)
            let replace = PreparedEpisodeAttemptPolicy.needsNewSelection(
                preparedAt: preparedAt, now: atWindow, position: runtime - 360, duration: runtime)
            expect(replace == (minutes >= 50), "projected 30-minute lifetime includes the countdown for \(minutes) minutes")
            expect(!PreparedEpisodeAttemptPolicy.needsNewSelection(
                preparedAt: preparedAt, now: atWindow, position: runtime - 361, duration: runtime),
                "do not reselect before the six-minute window")
            var simulated = PreparedEpisodeAttemptPolicy()
            let early = simulated.evaluate(targetEpisodeID: "show:1:2", position: acquired,
                                           duration: runtime, now: 100)!
            _ = simulated.complete(early, succeeded: true, now: 101)
            let attempt = simulated.evaluate(targetEpisodeID: "show:1:2", position: runtime - 360,
                duration: runtime, now: 2000, replaceForAdvance: replace)
            if minutes >= 50 {
                expect(attempt?.nearCredits == true && attempt?.refreshesReadyValue == false,
                       "an expiring pick needs a fresh selection, not a speculative URL refresh")
                if let attempt {
                    _ = simulated.complete(attempt, succeeded: false, now: 2001)
                    expect(simulated.evaluate(targetEpisodeID: "show:1:2", position: runtime - 50,
                        duration: runtime, now: 2300, replaceForAdvance: true) == nil,
                        "a failed final replacement cannot spend another request")
                }
            } else {
                expect(attempt?.refreshesReadyValue == true, "a short episode keeps its original receipt")
            }
        }
        expect(PreparedEpisodeAttemptPolicy.needsNewSelection(preparedAt: preparedAt, now: preparedAt.addingTimeInterval(-1),
            position: 1_150, duration: 1_500), "backwards wall time cannot validate an old candidate")
        var ttl = PreparedEpisodeAttemptPolicy()
        ttl.preparedValueExpired()
        expect(!ttl.ready && ttl.evaluate(
            targetEpisodeID: "show:1:2", position: 10, duration: 1_000, now: 0
        ) == nil, "expiry before any ready value is inert")
        let ttlFirst = ttl.evaluate(targetEpisodeID: "show:1:2", position: 400, duration: 1_000, now: 0)!
        _ = ttl.complete(ttlFirst, succeeded: true, now: 10)
        ttl.preparedValueExpired()
        let ttlRefresh = ttl.evaluate(
            targetEpisodeID: "show:1:2", position: 500, duration: 1_000, now: 1_800
        )
        expect(
            ttlRefresh?.refreshesReadyValue == true,
            "an expired ready value is re-resolved before it can be used"
        )
        expect(
            ttlRefresh.map { ttl.complete($0, succeeded: false, now: 1_810) } == .keptPrevious,
            "a failed refresh keeps the old value for the consumer's own freshness check"
        )
        expect(
            ttl.evaluate(targetEpisodeID: "show:1:2", position: 510, duration: 1_000, now: 1_820) == nil,
            "a failed refresh backs off instead of relaunching on every tick"
        )
        let ttlRetry = ttl.evaluate(
            targetEpisodeID: "show:1:2", position: 600, duration: 1_000,
            now: 1_810 + PreparedEpisodeAttemptPolicy.refreshRetryDelay
        )
        expect(ttlRetry?.refreshesReadyValue == true, "the refresh retries after its backoff")
        expect(
            ttlRetry.map { ttl.complete($0, succeeded: true, now: 2_000) } == .ready,
            "a successful refresh replaces the ready value"
        )
        expect(
            ttl.evaluate(targetEpisodeID: "show:1:2", position: 700, duration: 1_000, now: 2_100) == nil,
            "a refreshed value stays quiet until it expires again"
        )
        var ttlBounded = PreparedEpisodeAttemptPolicy()
        let boundedFirst = ttlBounded.evaluate(
            targetEpisodeID: "show:1:2", position: 400, duration: 1_000, now: 0
        )!
        _ = ttlBounded.complete(boundedFirst, succeeded: true, now: 0)
        var refreshLaunches = 0
        var clock: TimeInterval = 2_000
        for _ in 0 ..< 10 {
            ttlBounded.preparedValueExpired()
            if let attempt = ttlBounded.evaluate(
                targetEpisodeID: "show:1:2", position: 500, duration: 1_000, now: clock
            ) {
                refreshLaunches += 1
                _ = ttlBounded.complete(attempt, succeeded: false, now: clock)
            }
            clock += PreparedEpisodeAttemptPolicy.refreshRetryDelay + 1
        }
        expect(
            refreshLaunches == PreparedEpisodeAttemptPolicy.maxRefreshFailures,
            "repeated refresh failures are bounded"
        )

        let torrentRequest = NextEpisodePreparationRequest(
            episodeID: "show:1:2",
            attemptSequence: 2,
            deadline: 100,
            nearCredits: false,
            protectedTorrentHash: nil
        )
        let canceledLease = PreparedTorrentEngineLease(
            request: torrentRequest,
            hash: String(repeating: "b", count: 40)
        )
        expect(
            !canceledLease.canWarm(for: torrentRequest),
            "a raw torrent cannot issue its range GET before create succeeds"
        )
        expect(
            !canceledLease.adopt(episodeID: "show:1:2", attemptSequence: 2),
            "an unready torrent engine cannot be admitted"
        )
        expect(canceledLease.abandon(), "cancellation owns the active lease cleanup")
        expect(!canceledLease.abandon(), "cancellation cleanup is exactly once")
        expect(
            !canceledLease.markCreateSucceeded(),
            "a late create completion cannot resurrect an abandoned lease"
        )

        let readyLease = PreparedTorrentEngineLease(
            request: torrentRequest,
            hash: String(repeating: "c", count: 40)
        )
        expect(readyLease.markCreateSucceeded(), "a 2xx tracker-bearing create marks readiness")
        expect(
            !readyLease.markCreateSucceeded(),
            "player admission cannot perform a second create transition"
        )
        expect(readyLease.canWarm(for: torrentRequest), "only the exact ready attempt may range-warm")
        expect(
            !readyLease.canAdmit(episodeID: "show:1:3", attemptSequence: 2),
            "another episode cannot steal the prepared engine"
        )
        expect(
            !readyLease.canAdmit(episodeID: "show:1:2", attemptSequence: 3),
            "a stale retry cannot steal the prepared engine"
        )
        expect(
            readyLease.adopt(episodeID: "show:1:2", attemptSequence: 2),
            "the exact admitted target adopts the already-created engine"
        )
        expect(
            !readyLease.abandon(),
            "stale invalidation cannot remove an adopted engine"
        )
        expect(
            !PreparedTorrentAdmissionPolicy.shouldRetireLease(
                playerCommandIssued: true,
                leaseAdopted: false
            ),
            "an accepted player command cannot remove its live torrent after a failed lease transition"
        )
        expect(
            PreparedTorrentAdmissionPolicy.shouldRetireLease(
                playerCommandIssued: false,
                leaseAdopted: false
            ),
            "a rejected player command leaves cleanup with the preparation owner"
        )
        expect(
            !PreparedTorrentAdmissionPolicy.shouldIssuePlaybackCreate(
                rawTorrent: true,
                leaseAdopted: true
            ),
            "an adopted raw-torrent preload suppresses the ordinary duplicate playback create"
        )
        expect(
            PreparedTorrentAdmissionPolicy.shouldIssuePlaybackCreate(
                rawTorrent: true,
                leaseAdopted: false
            ),
            "a cold raw torrent still receives its one ordinary playback create"
        )

        let canceledRequest = NextEpisodePreparationRequest(
            episodeID: "show:1:4",
            attemptSequence: 1,
            deadline: 100,
            nearCredits: false,
            protectedTorrentHash: nil
        )
        let canceledAfterTake = PreparedTorrentEngineLease(
            request: canceledRequest,
            hash: String(repeating: "e", count: 40)
        )
        expect(canceledAfterTake.markCreateSucceeded(), "cancellation fixture owns a ready engine")
        var cancellationRemoveCount = 0
        if canceledAfterTake.abandon(), !canceledAfterTake.protectsPlayingEngine {
            cancellationRemoveCount += 1
        }
        if canceledAfterTake.abandon(), !canceledAfterTake.protectsPlayingEngine {
            cancellationRemoveCount += 1
        }
        expect(
            cancellationRemoveCount == 1,
            "cancellation after retained take removes a non-protected engine exactly once"
        )

        let protectedHash = String(repeating: "f", count: 40)
        let staleRequest = NextEpisodePreparationRequest(
            episodeID: "show:1:5",
            attemptSequence: 2,
            deadline: 100,
            nearCredits: false,
            protectedTorrentHash: protectedHash.uppercased()
        )
        let staleAfterTake = PreparedTorrentEngineLease(
            request: staleRequest,
            hash: protectedHash
        )
        expect(staleAfterTake.markCreateSucceeded(), "staleness fixture owns a ready shared engine")
        var staleRemoveCount = 0
        if staleAfterTake.abandon(), !staleAfterTake.protectsPlayingEngine {
            staleRemoveCount += 1
        }
        expect(
            staleRemoveCount == 0,
            "staleness after retained take does not remove the protected playing engine"
        )

        let seasonPackHash = String(repeating: "d", count: 40)
        let seasonPackRequest = NextEpisodePreparationRequest(
            episodeID: "show:1:2",
            attemptSequence: 4,
            deadline: 100,
            nearCredits: true,
            protectedTorrentHash: seasonPackHash.uppercased()
        )
        let seasonPackLease = PreparedTorrentEngineLease(
            request: seasonPackRequest,
            hash: seasonPackHash
        )
        expect(
            seasonPackLease.protectsPlayingEngine,
            "canceling a same-hash season-pack preload preserves the playing engine"
        )

        // A ready raw-torrent value (lease L1 on hash H) is re-resolved in the re-warm window or after it
        // expired, and the refresh ranks the same torrent again, so it holds a second lease L2 on H. Retiring
        // L2 (canceled by the advance that consumed the value, or not retained) must leave H to L1, and once
        // L1 is gone (invalidated, or replaced by L2) the last owner of H must still remove it.
        let retainedHash = String(repeating: "c", count: 40)
        func retainedTorrentFixture() -> PreparedTorrentEngineLease {
            let lease = PreparedTorrentEngineLease(
                request: NextEpisodePreparationRequest(
                    episodeID: "show:1:6",
                    attemptSequence: 1,
                    deadline: 100,
                    nearCredits: false,
                    protectedTorrentHash: nil
                ),
                hash: retainedHash
            )
            _ = lease.markCreateSucceeded()
            return lease
        }
        func refreshTorrentLease(
            retaining retained: PreparedTorrentEngineLease?,
            hash: String
        ) -> PreparedTorrentEngineLease {
            let refresh = PreparedEpisodeAttemptPolicy.Attempt(
                targetEpisodeID: "show:1:6",
                sequence: 2,
                nearCredits: false,
                refreshesReadyValue: true,
                deadline: 100
            )
            let lease = PreparedTorrentEngineLease(
                request: refresh.preparationRequest(
                    protectedTorrentHash: nil,
                    retainedTorrentLease: retained
                ),
                hash: hash
            )
            _ = lease.markCreateSucceeded()
            return lease
        }
        /// The cleanup decision both production retire paths make for a lease no current hash protects.
        func removals(retiring lease: PreparedTorrentEngineLease) -> Int {
            var count = 0
            for _ in 0..<2 where lease.abandon() && !lease.protectsPlayingEngine { count += 1 }
            return count
        }

        let retainedWhileRefreshing = retainedTorrentFixture()
        let sameHashRefresh = refreshTorrentLease(
            retaining: retainedWhileRefreshing,
            hash: retainedHash.uppercased()
        )
        expect(
            sameHashRefresh.request.retainedTorrentLease === retainedWhileRefreshing,
            "a refresh request carries the retained value's torrent lease"
        )
        expect(
            removals(retiring: sameHashRefresh) == 0,
            "retiring a same-hash refresh lease never removes the engine the retained value streams from"
        )
        expect(
            retainedWhileRefreshing.currentDisposition == .active,
            "the retained lease still owns its engine after the refresh lease is retired"
        )

        let consumedByAdvance = retainedTorrentFixture()
        let canceledByAdvance = refreshTorrentLease(retaining: consumedByAdvance, hash: retainedHash)
        expect(
            consumedByAdvance.adopt(episodeID: "show:1:6", attemptSequence: 1),
            "the advance adopts the consumed retained lease"
        )
        expect(
            removals(retiring: canceledByAdvance) == 0,
            "a refresh canceled by the advance does not remove the engine that advance adopted"
        )

        let invalidatedRetained = retainedTorrentFixture()
        let orphanedRefresh = refreshTorrentLease(retaining: invalidatedRetained, hash: retainedHash)
        expect(
            removals(retiring: invalidatedRetained) == 1,
            "invalidating the retained value removes its engine once"
        )
        expect(
            removals(retiring: orphanedRefresh) == 1,
            "a refresh lease whose retained value was invalidated removes the engine its create may have revived"
        )

        let replacedRetained = retainedTorrentFixture()
        let promotedRefresh = refreshTorrentLease(retaining: replacedRetained, hash: retainedHash)
        expect(replacedRetained.abandon(), "a same-hash refresh retires the replaced receipt without removal")
        expect(
            removals(retiring: promotedRefresh) == 1,
            "the promoted refresh lease is the engine's last owner, so invalidating it removes the engine"
        )

        let otherHashRetained = retainedTorrentFixture()
        let otherHashRefresh = refreshTorrentLease(
            retaining: otherHashRetained,
            hash: String(repeating: "b", count: 40)
        )
        expect(
            removals(retiring: otherHashRefresh) == 1,
            "a refresh lease on a different torrent is still removed while the retained value lives"
        )
        expect(
            otherHashRetained.currentDisposition == .active,
            "removing a different-hash refresh leaves the retained lease untouched"
        )

        let regularAttempt = PreparedEpisodeAttemptPolicy.Attempt(
            targetEpisodeID: "show:1:6",
            sequence: 1,
            nearCredits: false,
            refreshesReadyValue: false,
            deadline: 100
        )
        expect(
            regularAttempt.preparationRequest(
                protectedTorrentHash: nil,
                retainedTorrentLease: retainedTorrentFixture()
            ).retainedTorrentLease == nil,
            "a regular attempt never carries a retained torrent lease"
        )

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let detail = try? String(
            contentsOf: root.appendingPathComponent("app/SourcesiOS/iOSDetailView.swift"),
            encoding: .utf8
        )
        let player = try? String(
            contentsOf: root.appendingPathComponent("app/Sources/PlayerScreen.swift"),
            encoding: .utf8
        )
        if let player, let accepted = player.range(of: "guard accepted, completion == .ready, let result"),
           let publish = player.range(of: "preparedEpisode = result", range: accepted.upperBound..<player.endIndex) {
            let handoff = player[accepted.upperBound..<publish.lowerBound]
            expect(handoff.contains("!attempt.refreshesReadyValue") && handoff.contains("nextVideo.invalidate()"),
                   "a fresh selection after a pause drops old bytes even when the add-on reuses its URL")
        } else {
            expect(false, "missing acceptance of replacement episode")
        }
        if let detail,
           let create = detail.range(of: "prepareWarmTorrentEngine(best, request: request)"),
           let range = detail.range(of: "var mediaRequest = URLRequest(url: url)",
                                    range: create.upperBound..<detail.endIndex),
           let retained = detail.range(of: "torrentPreparationLease: torrentLease",
                                       range: range.upperBound..<detail.endIndex) {
            expect(create.lowerBound < range.lowerBound && range.lowerBound < retained.lowerBound,
                   "production awaits tracker-aware create before range GET and retains the lease")
        } else {
            expect(false, "production awaits tracker-aware create before range GET and retains the lease")
        }
        expect(
            detail?.contains("TorrentTrackers.sources(forHash: hash, streamSources: stream.sources)") == true
                && detail?.contains("TorrentCreateTransport.shared.create(") == true,
            "production create carries the stream tracker set through the no-redirect transport"
        )
        expect(
            player?.contains("preparedTorrentLeaseIsAdmissible(") == true
                && player?.contains("admissionLease.adopt(") == true
                && player?.contains("retirePreparedTorrentEngine(preparedEpisode?.torrentPreparationLease, reason: reason)") == true,
            "production admission adopts exactly once and invalidation retires the old lease"
        )
        expect(
            player?.contains(
                "retainedTorrentLease: preparedEpisode?.torrentPreparationLease"
            ) == true,
            "production hands a refresh attempt the retained value's torrent lease"
        )
        expect(
            detail?.contains("let shouldRemove = !lease.protectsPlayingEngine") == true,
            "preparer cleanup spares every engine the lease reports protected"
        )
        expect(
            player?.contains("admissionCommandIssued = issued") == true
                && player?.contains("PreparedTorrentAdmissionPolicy.shouldRetireLease(") == true,
            "production transfers cleanup safety at the accepted player-command boundary"
        )
        if let player,
           let taskStart = player.range(of: "episodeResolutionTask = Task { @MainActor in"),
           let leaseOwner = player.range(
            of: "let admissionLease = retainedPreparedEpisode?.torrentPreparationLease",
            range: taskStart.upperBound..<player.endIndex
           ),
           let cleanup = player.range(
            of: "defer {",
            range: leaseOwner.upperBound..<player.endIndex
           ),
           let resolve = player.range(
            of: "let resolved: PlayerEpisodeStream?",
            range: cleanup.upperBound..<player.endIndex
           ) {
            expect(
                leaseOwner.lowerBound < cleanup.lowerBound && cleanup.lowerBound < resolve.lowerBound,
                "production installs retained-lease cleanup before any resolve or stale-generation return"
            )
        } else {
            expect(false, "production installs retained-lease cleanup before any resolve or stale-generation return")
        }
        // The player evaluates on every accepted tick, on a copy. A tick that launches nothing leaves the
        // copy equal to the policy, which is how the player knows it can skip building a source owner.
        var ticking = PreparedEpisodeAttemptPolicy()
        let firstAttempt = ticking.evaluate(targetEpisodeID: "show:1:2", position: 600, duration: 1_200, now: 100)
        expect(firstAttempt != nil, "the first committed tick launches the attempt")
        var duringAttempt = ticking
        expect(
            duringAttempt.evaluate(targetEpisodeID: "show:1:2", position: 620, duration: 1_200, now: 120) == nil
                && duringAttempt == ticking,
            "a tick during an active attempt launches nothing and changes nothing"
        )
        if let firstAttempt { _ = ticking.complete(firstAttempt, succeeded: true, now: 130) }
        var whileReady = ticking
        expect(
            whileReady.evaluate(targetEpisodeID: "show:1:2", position: 640, duration: 1_200, now: 140) == nil
                && whileReady == ticking,
            "a tick with a fresh ready value launches nothing and changes nothing"
        )
        var whileAdvancing = ticking
        expect(
            whileAdvancing.evaluate(targetEpisodeID: "show:1:3", position: 640, duration: 1_200, now: 150,
                                    advanceInFlightTo: "show:1:2") == nil && whileAdvancing == ticking,
            "a tick during an advance launches nothing and changes nothing"
        )
        var expired = ticking
        expired.preparedValueExpired()
        expect(
            expired != ticking
                && expired.evaluate(targetEpisodeID: "show:1:2", position: 660, duration: 1_200, now: 160) != nil,
            "an expired ready value changes the policy and launches its refresh"
        )

        // A refresh never replaces the retained source with a different one (2026-12-12 incident: the 75 %
        // re-warm swapped a ready debrid HTTP value for a raw P2P torrent that decoded 640x480).
        let incidentHash = "ABCDEF0123456789ABCDEF0123456789ABCDEF01"
        let retainedDebridHTTP = PreparedSourceIdentity(
            sourceURL: "https://addon.debrid.example/resolve/s2e16.mkv", infoHash: nil, fileIdx: nil,
            playbackURL: "https://addon.debrid.example/resolve/s2e16.mkv"
        )
        let refreshedRawTorrent = PreparedSourceIdentity(
            sourceURL: nil, infoHash: incidentHash, fileIdx: 3,
            playbackURL: "http://127.0.0.1:11470/\(incidentHash.lowercased())/3"
        )
        let refreshedRawTorrentLowercased = PreparedSourceIdentity(
            sourceURL: nil, infoHash: incidentHash.lowercased(), fileIdx: 3,
            playbackURL: "http://127.0.0.1:11470/\(incidentHash.lowercased())/3"
        )
        expect(
            !PreparedEpisodeRetentionPolicy.admitsRefreshReplacement(
                retained: retainedDebridHTTP, refreshed: refreshedRawTorrent
            ),
            "a refresh never replaces a debrid HTTP value with a raw P2P torrent"
        )
        expect(
            PreparedEpisodeRetentionPolicy.admitsRefreshReplacement(
                retained: refreshedRawTorrent, refreshed: refreshedRawTorrentLowercased
            ),
            "the same raw torrent re-created by a refresh is the same source (hash compared case-insensitively)"
        )
        expect(
            !PreparedEpisodeRetentionPolicy.admitsRefreshReplacement(
                retained: refreshedRawTorrent,
                refreshed: PreparedSourceIdentity(
                    sourceURL: nil, infoHash: incidentHash, fileIdx: 4,
                    playbackURL: "http://127.0.0.1:11470/\(incidentHash.lowercased())/4"
                )
            ),
            "another file of the same season pack is a different source"
        )
        let retainedDebridRef = PreparedSourceIdentity(
            sourceURL: nil, infoHash: incidentHash, fileIdx: 3,
            debridService: "realDebrid", debridInfoHash: incidentHash, debridFileIdx: 3, debridFileId: 7,
            playbackURL: "https://download.debrid.example/minted-a/s2e16.mkv"
        )
        let refreshedDebridRef = PreparedSourceIdentity(
            sourceURL: nil, infoHash: incidentHash.lowercased(), fileIdx: 3,
            debridService: "realDebrid", debridInfoHash: incidentHash.lowercased(), debridFileIdx: 3,
            debridFileId: 7,
            playbackURL: "https://download.debrid.example/minted-b/s2e16.mkv"
        )
        expect(
            PreparedEpisodeRetentionPolicy.admitsRefreshReplacement(
                retained: retainedDebridRef, refreshed: refreshedDebridRef
            ),
            "the same debrid ref with a newly minted link is the same source"
        )
        expect(
            !PreparedEpisodeRetentionPolicy.admitsRefreshReplacement(
                retained: retainedDebridRef, refreshed: refreshedRawTorrent
            ),
            "a debrid-resolved torrent never yields to the same hash streamed raw over P2P"
        )
        expect(
            !PreparedEpisodeRetentionPolicy.admitsRefreshReplacement(
                retained: retainedDebridHTTP,
                refreshed: PreparedSourceIdentity(
                    sourceURL: "https://other.example/stream/s2e16.mkv", infoHash: nil, fileIdx: nil,
                    playbackURL: "https://other.example/stream/s2e16.mkv"
                )
            ),
            "two different HTTP links are different sources"
        )
        let retainedUsenet = PreparedSourceIdentity(
            sourceURL: "https://indexer.example/nzb/abc.nzb", infoHash: nil, fileIdx: nil,
            debridService: "torBox", debridInfoHash: "", debridFileIdx: nil, debridFileId: nil,
            playbackURL: "http://127.0.0.1:11471/usenet/first"
        )
        expect(
            PreparedEpisodeRetentionPolicy.admitsRefreshReplacement(
                retained: retainedUsenet,
                refreshed: PreparedSourceIdentity(
                    sourceURL: "https://indexer.example/nzb/abc.nzb", infoHash: nil, fileIdx: nil,
                    debridService: "torBox", debridInfoHash: "", debridFileIdx: nil, debridFileId: nil,
                    playbackURL: "http://127.0.0.1:11471/usenet/second"
                )
            ),
            "the same NZB re-resolved to a new local stream is the same source"
        )
        expect(
            !PreparedEpisodeRetentionPolicy.admitsRefreshReplacement(
                retained: retainedUsenet,
                refreshed: PreparedSourceIdentity(
                    sourceURL: "https://indexer.example/nzb/other.nzb", infoHash: nil, fileIdx: nil,
                    debridService: "torBox", debridInfoHash: "", debridFileIdx: nil, debridFileId: nil,
                    playbackURL: "http://127.0.0.1:11471/usenet/second"
                )
            ),
            "a different NZB is a different source even through the same service"
        )

        // The six-minute rewarm keeps the 40 percent value when the refresh returns another source. Replay of
        // the incident clock: duration 1398.037 s, uptime 3209 at the gate, ready at 3230, refresh at 4144
        // (value 914 s old), refresh completion at 4177. The forty percent gate is 559.215 s, so the tick that
        // launched attempt 1 (heartbeat-truncated as 558/1398) sat just past it.
        var incident = PreparedEpisodeAttemptPolicy()
        let incidentDuration = 1_398.037
        let incidentFirst = incident.evaluate(
            targetEpisodeID: "show:2:16", position: 559.3, duration: incidentDuration, now: 3_209
        )
        expect(
            incidentFirst?.sequence == 1 && incidentFirst?.refreshesReadyValue == false,
            "the incident's forty percent tick launches attempt 1"
        )
        expect(
            incidentFirst.map { incident.complete($0, succeeded: true, now: 3_230) } == .ready,
            "attempt 1 (the debrid HTTP pick) becomes the ready value"
        )
        let incidentRefresh = incident.evaluate(
            targetEpisodeID: "show:2:16", position: 1_048.6, duration: incidentDuration, now: 4_144
        )
        expect(
            incidentRefresh?.sequence == 2 && incidentRefresh?.refreshesReadyValue == true,
            "the final window refreshes the 914 s old value"
        )
        expect(
            incidentRefresh.map {
                incident.complete(
                    $0,
                    succeeded: PreparedEpisodeRetentionPolicy.admitsRefreshReplacement(
                        retained: retainedDebridHTTP, refreshed: refreshedRawTorrentLowercased
                    ),
                    now: 4_177
                )
            } == .keptPrevious,
            "a refresh that comes back with the raw torrent keeps the debrid value"
        )
        expect(
            incident.ready && incident.readyAt == 3_230,
            "the forty percent value stays ready with its original readiness time"
        )
        expect(
            incident.evaluate(
                targetEpisodeID: "show:2:16", position: 1_300, duration: incidentDuration, now: 4_300
            ) == nil,
            "nothing else re-resolves the value before the advance"
        )

        // A same-source rewarm drops the value only for a status that proves the link is gone: 404 or 410, or
        // a 403 that a second probe answers with 403 again. 408, 425, 429 and every 5xx say the server is busy
        // or failing, not that the link died (2026-12-13: one 429 or 503 on the 75 percent rewarm dropped the
        // prepared episode and the advance resolved cold). A timeout proves nothing and keeps the value.
        expect(
            [404, 410].allSatisfy { PreparedEpisodeRewarmPolicy.verdict(statusCode: $0) == .dead },
            "404 and 410 prove the retained link dead"
        )
        expect(
            PreparedEpisodeRewarmPolicy.verdict(statusCode: 403) == .deadIfConfirmed,
            "a 403 is dead only when a second probe confirms it"
        )
        expect(
            [408, 425, 429, 500, 502, 503, 504, 599].allSatisfy {
                PreparedEpisodeRewarmPolicy.verdict(statusCode: $0) == .transient
            },
            "408, 425, 429 and every 5xx are transient"
        )
        expect(
            [nil, 200, 206, 302, 400, 401, 451].allSatisfy { (status: Int?) -> Bool in
                PreparedEpisodeRewarmPolicy.verdict(statusCode: status) == .inconclusive
            },
            "a timeout, a server that ignored Range or any other status proves nothing"
        )

        func readyForRewarm() -> (PreparedEpisodeAttemptPolicy, PreparedEpisodeAttemptPolicy.Attempt?) {
            var policy = PreparedEpisodeAttemptPolicy()
            let first = policy.evaluate(targetEpisodeID: "show:1:2", position: 400, duration: 1_000, now: 0)
            _ = first.map { policy.complete($0, succeeded: true, now: 10) }
            let rewarm = policy.evaluate(targetEpisodeID: "show:1:2", position: 760, duration: 1_000, now: 500)
            return (policy, rewarm)
        }

        // A transient status keeps the value and schedules exactly one retry after the backoff.
        let busyStart = readyForRewarm()
        var busy = busyStart.0
        let busyRewarm = busyStart.1
        expect(
            busyRewarm.map { busy.complete($0, succeeded: false, now: 510) } == .keptPrevious,
            "a rewarm that answered 503 completes as kept previous"
        )
        let busyRefusal = busyRewarm.map { busy.rewarmRefused($0, statusCode: 503, now: 510) }
        expect(
            busyRefusal == .retryScheduled(at: 510 + PreparedEpisodeAttemptPolicy.rewarmRetryDelay)
                && busy.ready && busy.readyAt == 10,
            "a transient status keeps the ready value and schedules one retry with backoff"
        )
        expect(
            busy.evaluate(targetEpisodeID: "show:1:2", position: 770, duration: 1_000, now: 520) == nil,
            "the retry waits out its backoff"
        )
        do {
            let delay = PreparedEpisodeRewarmPolicy.RetryBudget.delay
            var budget = PreparedEpisodeRewarmPolicy.RetryBudget()
            expect(
                budget.refused(statusCode: 503, confirmingForbidden: false, now: 100) == .retryScheduled(at: 100 + delay)
                    && budget.takeDueRetry(now: 100 + delay - 0.001) == nil,
                "a scheduled retry is not due a moment before its backoff ends"
            )
            expect(
                budget.takeDueRetry(now: 100 + delay) == false && budget.takeDueRetry(now: 100 + delay + 1) == nil,
                "it is due exactly when the backoff ends, and is taken once"
            )
        }
        let busyRetry = busy.evaluate(
            targetEpisodeID: "show:1:2", position: 790, duration: 1_000,
            now: 510 + PreparedEpisodeAttemptPolicy.rewarmRetryDelay
        )
        expect(
            busyRetry?.refreshesReadyValue == true && busyRetry?.confirmsForbidden == false,
            "after the backoff the value is re-warmed once more, same source"
        )
        _ = busyRetry.map { busy.complete($0, succeeded: false, now: 600) }
        expect(
            busyRetry.map { busy.rewarmRefused($0, statusCode: 429, now: 600) } == .kept && busy.ready,
            "a second transient status keeps the value without another retry"
        )
        expect(
            busy.evaluate(targetEpisodeID: "show:1:2", position: 900, duration: 1_000, now: 700) == nil
                && busy.evaluate(targetEpisodeID: "show:1:2", position: 990, duration: 1_000, now: 900) == nil,
            "the transient retry is spent once per target"
        )

        // A retry that succeeds renews the value.
        var recovered = readyForRewarm()
        _ = recovered.1.map { recovered.0.complete($0, succeeded: false, now: 510) }
        _ = recovered.1.map { recovered.0.rewarmRefused($0, statusCode: 502, now: 510) }
        let recoveredRetry = recovered.0.evaluate(
            targetEpisodeID: "show:1:2", position: 790, duration: 1_000, now: 540
        )
        expect(
            recoveredRetry.map { recovered.0.complete($0, succeeded: true, now: 545) } == .ready
                && recovered.0.readyAt == 545,
            "a retry that warms renews the value"
        )

        // 404 and 410 drop the value at once.
        var gone = readyForRewarm()
        _ = gone.1.map { gone.0.complete($0, succeeded: false, now: 510) }
        expect(
            gone.1.map { gone.0.rewarmRefused($0, statusCode: 410, now: 510) } == .deadLink,
            "a 410 proves the link dead with no retry"
        )

        // A 403 is probed a second time; only a second 403 drops the value.
        var forbidden = readyForRewarm()
        _ = forbidden.1.map { forbidden.0.complete($0, succeeded: false, now: 510) }
        expect(
            forbidden.1.map { forbidden.0.rewarmRefused($0, statusCode: 403, now: 510) }
                == .retryScheduled(at: 510 + PreparedEpisodeAttemptPolicy.rewarmRetryDelay)
                && forbidden.0.ready,
            "a first 403 keeps the value and schedules a confirming probe"
        )
        let confirming = forbidden.0.evaluate(
            targetEpisodeID: "show:1:2", position: 790, duration: 1_000,
            now: 510 + PreparedEpisodeAttemptPolicy.rewarmRetryDelay
        )
        expect(confirming?.confirmsForbidden == true, "the second probe is marked as the 403 confirmation")
        _ = confirming.map { forbidden.0.complete($0, succeeded: false, now: 540) }
        expect(
            confirming.map { forbidden.0.rewarmRefused($0, statusCode: 403, now: 540) } == .deadLink,
            "a second 403 confirms the dead link"
        )
        var forbiddenThenBusy = readyForRewarm()
        _ = forbiddenThenBusy.1.map { forbiddenThenBusy.0.complete($0, succeeded: false, now: 510) }
        _ = forbiddenThenBusy.1.map { forbiddenThenBusy.0.rewarmRefused($0, statusCode: 403, now: 510) }
        let unconfirmed = forbiddenThenBusy.0.evaluate(
            targetEpisodeID: "show:1:2", position: 790, duration: 1_000, now: 540
        )
        _ = unconfirmed.map { forbiddenThenBusy.0.complete($0, succeeded: false, now: 545) }
        expect(
            unconfirmed.map { forbiddenThenBusy.0.rewarmRefused($0, statusCode: 503, now: 545) } == .kept
                && forbiddenThenBusy.0.ready,
            "a 403 the second probe does not repeat keeps the value"
        )

        // Any other status, or none at all, keeps the value with no retry.
        var unknown = readyForRewarm()
        _ = unknown.1.map { unknown.0.complete($0, succeeded: false, now: 510) }
        expect(
            unknown.1.map { unknown.0.rewarmRefused($0, statusCode: 401, now: 510) } == .kept
                && unknown.0.evaluate(targetEpisodeID: "show:1:2", position: 900, duration: 1_000, now: 900) == nil,
            "an inconclusive status keeps the value and schedules nothing"
        )
        var nextTarget = busy
        expect(
            nextTarget.evaluate(targetEpisodeID: "show:1:3", position: 400, duration: 1_000, now: 1_000)?
                .sequence == 1,
            "a new target starts with its own transient retry"
        )

        var deadLink = PreparedEpisodeAttemptPolicy()
        let deadFirst = deadLink.evaluate(
            targetEpisodeID: "show:1:2", position: 400, duration: 1_000, now: 0
        )
        _ = deadFirst.map { deadLink.complete($0, succeeded: true, now: 10) }
        let deadRefresh = deadLink.evaluate(
            targetEpisodeID: "show:1:2", position: 760, duration: 1_000, now: 500
        )
        expect(
            deadRefresh.map { deadLink.complete($0, succeeded: false, now: 510) } == .keptPrevious,
            "the failed rewarm completes as kept previous"
        )
        deadLink.retainedValueDied()
        expect(!deadLink.ready && deadLink.readyAt == nil, "a dead retained link is dropped")
        expect(
            deadLink.evaluate(targetEpisodeID: "show:1:2", position: 800, duration: 1_000, now: 600) == nil
                && deadLink.evaluate(
                    targetEpisodeID: "show:1:2", position: 950, duration: 1_000, now: 900
                ) == nil,
            "after a dead link no new preparation runs for that target, near credits included"
        )
        expect(
            deadLink.evaluate(targetEpisodeID: "show:1:3", position: 400, duration: 1_000, now: 1_000)?
                .sequence == 1,
            "the following episode prepares normally"
        )

        // A slow raw torrent warm is not retained (2026-12-12: the prepared torrent's 8 MiB head took 14.3 s,
        // about 0.56 MiB/s, and the advance then sat 24.6 s in open). HTTP values are never gated.
        let warmHead = 8 * 1_024 * 1_024
        expect(
            PreparedTorrentAdmissionPolicy.warmHeadBytes == warmHead
                && PreparedTorrentAdmissionPolicy.warmHeadMaxSeconds == 6,
            "a prepared raw torrent must deliver its 8 MiB head within 6 s"
        )
        expect(
            !PreparedTorrentAdmissionPolicy.admitsWarm(rawTorrent: true, bytes: warmHead, elapsed: 14.3),
            "the incident's 14.3 s raw torrent head warm is refused"
        )
        expect(
            PreparedTorrentAdmissionPolicy.admitsWarm(rawTorrent: true, bytes: warmHead, elapsed: 3),
            "a raw torrent whose 8 MiB head arrives in 3 s is kept"
        )
        expect(
            PreparedTorrentAdmissionPolicy.admitsWarm(rawTorrent: false, bytes: warmHead, elapsed: 20),
            "an HTTP value is not gated by its warm time"
        )
        expect(
            !PreparedTorrentAdmissionPolicy.admitsWarm(rawTorrent: true, bytes: 4 * 1_024 * 1_024, elapsed: 2),
            "a raw torrent head that came back short is refused however fast it was"
        )
        expect(
            PreparedTorrentAdmissionPolicy.admitsWarm(rawTorrent: true, bytes: warmHead, elapsed: 6)
                && !PreparedTorrentAdmissionPolicy.admitsWarm(rawTorrent: true, bytes: warmHead, elapsed: 6.01),
            "the gate refuses only a head that took longer than 6 s"
        )
        expect(
            !PreparedTorrentAdmissionPolicy.admitsWarm(rawTorrent: true, bytes: 0, elapsed: 0)
                && !PreparedTorrentAdmissionPolicy.admitsWarm(rawTorrent: true, bytes: warmHead, elapsed: .nan)
                && !PreparedTorrentAdmissionPolicy.admitsWarm(rawTorrent: true, bytes: warmHead, elapsed: -1),
            "a raw torrent with no warm, or with an unmeasurable one, is refused"
        )
        expect(
            PreparedTorrentAdmissionPolicy.admitsWarm(rawTorrent: false, bytes: 0, elapsed: .infinity),
            "an HTTP value that skipped or failed its warm is still not gated"
        )
        let tvHead = 32 * 1_024 * 1_024
        expect(
            PreparedTorrentAdmissionPolicy.admitsWarm(
                rawTorrent: true, bytes: tvHead, elapsed: 20, requestedBytes: tvHead
            )
                && !PreparedTorrentAdmissionPolicy.admitsWarm(
                    rawTorrent: true, bytes: tvHead, elapsed: 57, requestedBytes: tvHead
                ),
            "the tvOS 32 MiB head is held to the same rate (24 s), so 0.56 MiB/s is refused there too"
        )
        expect(
            !PreparedTorrentAdmissionPolicy.admitsWarm(
                rawTorrent: true, bytes: warmHead, elapsed: 1, requestedBytes: tvHead
            ),
            "a tvOS head that came back short of its 32 MiB is refused"
        )

        /// Completes `attempt` when the policy launched one; nil when it launched nothing.
        func completeIfLaunched(
            _ policy: inout PreparedEpisodeAttemptPolicy,
            _ attempt: PreparedEpisodeAttemptPolicy.Attempt?,
            succeeded: Bool,
            now: TimeInterval
        ) -> PreparedEpisodeAttemptPolicy.Completion? {
            guard let attempt else { return nil }
            return policy.complete(attempt, succeeded: succeeded, now: now)
        }

        // A retained raw torrent is re-warmed once inside the near credits window. Its engine keeps no demand
        // once a warm read ends, so its peers idle until the advance opens it; one same-source re-warm in the
        // last 100 s reads the head again plus a bounded tail.
        var keepWarm = PreparedEpisodeAttemptPolicy()
        let keepWarmFirst = keepWarm.evaluate(
            targetEpisodeID: "show:1:2", position: 400, duration: 1_000, now: 0, retainedIsRawTorrent: true
        )
        expect(
            completeIfLaunched(&keepWarm, keepWarmFirst, succeeded: true, now: 10) == .ready,
            "the raw torrent becomes the ready value"
        )
        let keepWarmTransport = keepWarm.evaluate(
            targetEpisodeID: "show:1:2", position: 760, duration: 1_000, now: 750, retainedIsRawTorrent: true
        )
        expect(
            keepWarmTransport?.refreshesReadyValue == true && keepWarmTransport?.nearCredits == false,
            "the final six minutes re-warms the 740 s old raw torrent as before"
        )
        expect(
            completeIfLaunched(&keepWarm, keepWarmTransport, succeeded: true, now: 760) == .ready,
            "the six-minute re-warm renews the value"
        )
        expect(
            keepWarm.evaluate(
                targetEpisodeID: "show:1:2", position: 899, duration: 1_000, now: 899, retainedIsRawTorrent: true
            ) == nil,
            "after the final window settles nothing runs before the last 100 s"
        )
        let keepWarmCredits = keepWarm.evaluate(
            targetEpisodeID: "show:1:2", position: 900, duration: 1_000, now: 900, retainedIsRawTorrent: true
        )
        expect(
            keepWarmCredits?.refreshesReadyValue == true && keepWarmCredits?.nearCredits == true
                && keepWarmCredits?.sequence == 3,
            "inside the last 100 s the retained raw torrent is re-warmed in place once"
        )
        expect(
            keepWarmCredits?.preparationRequest(protectedTorrentHash: nil).nearCredits == true,
            "the keep warm request tells the preparer to read the tail as well as the head"
        )
        expect(
            completeIfLaunched(&keepWarm, keepWarmCredits, succeeded: true, now: 906) == .ready
                && keepWarm.readyAt == 906,
            "a completed keep warm renews the retained value"
        )
        expect(
            keepWarm.evaluate(
                targetEpisodeID: "show:1:2", position: 910, duration: 1_000, now: 910, retainedIsRawTorrent: true
            ) == nil
                && keepWarm.evaluate(
                    targetEpisodeID: "show:1:2", position: 990, duration: 1_000, now: 990, retainedIsRawTorrent: true
                ) == nil,
            "then nil on every later tick: exactly one keep warm per target"
        )

        var keepWarmMissed = PreparedEpisodeAttemptPolicy()
        let missedFirst = keepWarmMissed.evaluate(
            targetEpisodeID: "show:1:2", position: 400, duration: 1_000, now: 0, retainedIsRawTorrent: true
        )
        _ = completeIfLaunched(&keepWarmMissed, missedFirst, succeeded: true, now: 10)
        let missedTransport = keepWarmMissed.evaluate(
            targetEpisodeID: "show:1:2", position: 760, duration: 1_000, now: 750, retainedIsRawTorrent: true
        )
        _ = completeIfLaunched(&keepWarmMissed, missedTransport, succeeded: true, now: 760)
        let missedCredits = keepWarmMissed.evaluate(
            targetEpisodeID: "show:1:2", position: 905, duration: 1_000, now: 905, retainedIsRawTorrent: true
        )
        expect(
            completeIfLaunched(&keepWarmMissed, missedCredits, succeeded: false, now: 915) == .keptPrevious
                && keepWarmMissed.ready && keepWarmMissed.readyAt == 760,
            "a keep warm that proves nothing keeps the retained value as it was"
        )
        expect(
            keepWarmMissed.evaluate(
                targetEpisodeID: "show:1:2", position: 950, duration: 1_000, now: 950, retainedIsRawTorrent: true
            ) == nil,
            "a failed keep warm is not retried"
        )

        var keepWarmHTTP = PreparedEpisodeAttemptPolicy()
        let httpFirst = keepWarmHTTP.evaluate(
            targetEpisodeID: "show:1:2", position: 400, duration: 1_000, now: 0
        )
        _ = completeIfLaunched(&keepWarmHTTP, httpFirst, succeeded: true, now: 10)
        let httpTransport = keepWarmHTTP.evaluate(
            targetEpisodeID: "show:1:2", position: 760, duration: 1_000, now: 750
        )
        _ = completeIfLaunched(&keepWarmHTTP, httpTransport, succeeded: true, now: 760)
        expect(
            keepWarmHTTP.evaluate(
                targetEpisodeID: "show:1:2", position: 900, duration: 1_000, now: 900, retainedIsRawTorrent: false
            ) == nil
                && keepWarmHTTP.evaluate(
                    targetEpisodeID: "show:1:2", position: 990, duration: 1_000, now: 990, retainedIsRawTorrent: false
                ) == nil,
            "a retained HTTP value gets no near credits keep warm"
        )

        // A retained HTTP link whose final URL the advance may hand to the player gets one small refresh inside
        // the last 150 s, so that URL is minutes old at the advance, not most of an episode old.
        expect(PreparedEpisodeAttemptPolicy.transportRefreshRemainingSeconds == 150,
               "the near credits transport refresh window is the last 150 s")
        expect(PreparedEpisodeAttemptPolicy.isTransportRefreshWindow(position: 850, duration: 1_000)
                   && !PreparedEpisodeAttemptPolicy.isTransportRefreshWindow(position: 849, duration: 1_000)
                   && !PreparedEpisodeAttemptPolicy.isTransportRefreshWindow(position: .nan, duration: 1_000)
                   && PreparedEpisodeAttemptPolicy.isTransportRefreshWindow(position: 300, duration: 0)
                   && !PreparedEpisodeAttemptPolicy.isTransportRefreshWindow(position: 299, duration: 0),
               "the window opens 150 s before the end, or at the five minute gate without a duration")
        var refreshHTTP = PreparedEpisodeAttemptPolicy()
        let refreshFirst = refreshHTTP.evaluate(
            targetEpisodeID: "show:1:2", position: 1_600, duration: 3_000, now: 0, retainedRefreshesTransport: true
        )
        _ = completeIfLaunched(&refreshHTTP, refreshFirst, succeeded: true, now: 10)
        let refreshTransport = refreshHTTP.evaluate(
            targetEpisodeID: "show:1:2", position: 2_650, duration: 3_000, now: 2_640, retainedRefreshesTransport: true
        )
        expect(
            refreshTransport?.refreshesReadyValue == true && refreshTransport?.nearCredits == false,
            "the HTTP link re-warms once in the last six minutes"
        )
        _ = completeIfLaunched(&refreshHTTP, refreshTransport, succeeded: true, now: 2_650)
        expect(
            !refreshHTTP.isTransportSettled(targetEpisodeID: "show:1:2", retainedRefreshesTransport: true)
                && refreshHTTP.isTransportSettled(targetEpisodeID: "show:1:2", retainedRefreshesTransport: false),
            "a link still owed its near-credits refresh is not settled; a link never refreshed settles after its rewarm"
        )
        expect(
            refreshHTTP.evaluate(
                targetEpisodeID: "show:1:2", position: 2_849, duration: 3_000, now: 2_849, retainedRefreshesTransport: true
            ) == nil,
            "nothing more runs before the last 150 s"
        )
        let refreshCredits = refreshHTTP.evaluate(
            targetEpisodeID: "show:1:2", position: 2_850, duration: 3_000, now: 2_850, retainedRefreshesTransport: true
        )
        expect(
            refreshCredits?.refreshesReadyValue == true && refreshCredits?.nearCredits == true
                && refreshCredits?.sequence == 3,
            "inside the last 150 s the retained link is refreshed in place once, as a small near credits read"
        )
        expect(
            !refreshHTTP.isTransportSettled(targetEpisodeID: "show:1:2", retainedRefreshesTransport: true),
            "a refresh in flight is not settled, so the prefetch handoff never freezes the URL it replaces"
        )
        expect(
            completeIfLaunched(&refreshHTTP, refreshCredits, succeeded: true, now: 2_852) == .ready
                && refreshHTTP.readyAt == 2_852,
            "a completed refresh renews the retained value"
        )
        expect(
            refreshHTTP.isTransportSettled(targetEpisodeID: "show:1:2", retainedRefreshesTransport: true)
                && !refreshHTTP.isTransportSettled(targetEpisodeID: "show:1:3", retainedRefreshesTransport: true),
            "after the refresh the URL is final for its own target only"
        )
        expect(
            refreshHTTP.evaluate(
                targetEpisodeID: "show:1:2", position: 2_900, duration: 3_000, now: 2_900, retainedRefreshesTransport: true
            ) == nil
                && refreshHTTP.evaluate(
                    targetEpisodeID: "show:1:2", position: 2_990, duration: 3_000, now: 2_990,
                    retainedRefreshesTransport: true
                ) == nil,
            "then nil on every later tick: exactly one refresh per target"
        )

        var refreshMissed = PreparedEpisodeAttemptPolicy()
        let refreshMissedFirst = refreshMissed.evaluate(
            targetEpisodeID: "show:1:2", position: 1_600, duration: 3_000, now: 0, retainedRefreshesTransport: true
        )
        _ = completeIfLaunched(&refreshMissed, refreshMissedFirst, succeeded: true, now: 10)
        let refreshMissedTransport = refreshMissed.evaluate(
            targetEpisodeID: "show:1:2", position: 2_650, duration: 3_000, now: 2_640, retainedRefreshesTransport: true
        )
        _ = completeIfLaunched(&refreshMissed, refreshMissedTransport, succeeded: true, now: 2_650)
        let refreshMissedCredits = refreshMissed.evaluate(
            targetEpisodeID: "show:1:2", position: 2_860, duration: 3_000, now: 2_860, retainedRefreshesTransport: true
        )
        expect(
            completeIfLaunched(&refreshMissed, refreshMissedCredits, succeeded: false, now: 2_870) == .keptPrevious
                && refreshMissed.ready && refreshMissed.readyAt == 2_650
                && refreshMissed.evaluate(
                    targetEpisodeID: "show:1:2", position: 2_900, duration: 3_000, now: 2_900,
                    retainedRefreshesTransport: true
                ) == nil,
            "a refresh that proves nothing keeps the retained value and is not retried"
        )

        var refreshSeek = PreparedEpisodeAttemptPolicy()
        let refreshSeekFirst = refreshSeek.evaluate(
            targetEpisodeID: "show:1:2", position: 400, duration: 1_000, now: 0, retainedRefreshesTransport: true
        )
        _ = completeIfLaunched(&refreshSeek, refreshSeekFirst, succeeded: true, now: 10)
        let refreshSeekCredits = refreshSeek.evaluate(
            targetEpisodeID: "show:1:2", position: 950, duration: 1_000, now: 600, retainedRefreshesTransport: true
        )
        expect(
            refreshSeekCredits?.refreshesReadyValue == true && refreshSeekCredits?.nearCredits == true,
            "a viewer who seeks straight into the credits gets one re-warm that is also the refresh"
        )
        _ = completeIfLaunched(&refreshSeek, refreshSeekCredits, succeeded: true, now: 605)
        expect(
            refreshSeek.evaluate(
                targetEpisodeID: "show:1:2", position: 960, duration: 1_000, now: 610, retainedRefreshesTransport: true
            ) == nil,
            "no second refresh follows it"
        )

        var refreshFresh = PreparedEpisodeAttemptPolicy()
        let refreshFreshFirst = refreshFresh.evaluate(
            targetEpisodeID: "show:1:2", position: 860, duration: 1_000, now: 0, retainedRefreshesTransport: true
        )
        _ = completeIfLaunched(&refreshFresh, refreshFreshFirst, succeeded: true, now: 20)
        expect(
            refreshFresh.evaluate(
                targetEpisodeID: "show:1:2", position: 870, duration: 1_000, now: 30, retainedRefreshesTransport: true
            ) == nil
                && refreshFresh.evaluate(
                    targetEpisodeID: "show:1:2", position: 990, duration: 1_000, now: 150,
                    retainedRefreshesTransport: true
                ) == nil,
            "a link resolved moments before the window is already fresh and is not resolved again"
        )

        var refreshDead = PreparedEpisodeAttemptPolicy()
        let refreshDeadFirst = refreshDead.evaluate(
            targetEpisodeID: "show:1:2", position: 400, duration: 1_000, now: 0, retainedRefreshesTransport: true
        )
        _ = completeIfLaunched(&refreshDead, refreshDeadFirst, succeeded: true, now: 10)
        refreshDead.retainedValueDied()
        expect(
            refreshDead.evaluate(
                targetEpisodeID: "show:1:2", position: 900, duration: 1_000, now: 900, retainedRefreshesTransport: true
            ) == nil,
            "a dead retained link gets no refresh"
        )

        var keepWarmSeek = PreparedEpisodeAttemptPolicy()
        let seekFirst = keepWarmSeek.evaluate(
            targetEpisodeID: "show:1:2", position: 400, duration: 1_000, now: 0, retainedIsRawTorrent: true
        )
        _ = completeIfLaunched(&keepWarmSeek, seekFirst, succeeded: true, now: 10)
        let seekCredits = keepWarmSeek.evaluate(
            targetEpisodeID: "show:1:2", position: 950, duration: 1_000, now: 600, retainedIsRawTorrent: true
        )
        expect(
            seekCredits?.refreshesReadyValue == true && seekCredits?.nearCredits == true,
            "a viewer who seeks straight into the credits gets one re-warm that also keeps the torrent warm"
        )
        _ = completeIfLaunched(&keepWarmSeek, seekCredits, succeeded: true, now: 605)
        expect(
            keepWarmSeek.evaluate(
                targetEpisodeID: "show:1:2", position: 960, duration: 1_000, now: 610, retainedIsRawTorrent: true
            ) == nil,
            "that one re-warm is the keep warm: no second re-warm follows"
        )

        var keepWarmLate = PreparedEpisodeAttemptPolicy()
        let keepWarmLateFirst = keepWarmLate.evaluate(
            targetEpisodeID: "show:1:2", position: 920, duration: 1_000, now: 0, retainedIsRawTorrent: true
        )
        _ = completeIfLaunched(&keepWarmLate, keepWarmLateFirst, succeeded: true, now: 20)
        expect(
            keepWarmLate.evaluate(
                targetEpisodeID: "show:1:2", position: 940, duration: 1_000, now: 20, retainedIsRawTorrent: true
            ) == nil,
            "a raw torrent that became ready seconds ago is not re-warmed by the transport window"
        )
        let lateKeepWarm = keepWarmLate.evaluate(
            targetEpisodeID: "show:1:2", position: 941, duration: 1_000, now: 21, retainedIsRawTorrent: true
        )
        expect(
            lateKeepWarm?.refreshesReadyValue == true && lateKeepWarm?.nearCredits == true,
            "it still gets its one keep warm, which adds the tail read its preparation did not do"
        )
        var keepWarmDead = PreparedEpisodeAttemptPolicy()
        let deadTorrentFirst = keepWarmDead.evaluate(
            targetEpisodeID: "show:1:2", position: 400, duration: 1_000, now: 0, retainedIsRawTorrent: true
        )
        _ = completeIfLaunched(&keepWarmDead, deadTorrentFirst, succeeded: true, now: 10)
        let deadTorrentTransport = keepWarmDead.evaluate(
            targetEpisodeID: "show:1:2", position: 760, duration: 1_000, now: 750, retainedIsRawTorrent: true
        )
        _ = completeIfLaunched(&keepWarmDead, deadTorrentTransport, succeeded: false, now: 760)
        keepWarmDead.retainedValueDied()
        expect(
            keepWarmDead.evaluate(
                targetEpisodeID: "show:1:2", position: 960, duration: 1_000, now: 950, retainedIsRawTorrent: true
            ) == nil,
            "a dead retained link gets no keep warm"
        )

        // The keep warm reads a bounded tail after the head, so end-of-file container reads are on disk too.
        let fileLength = 734_003_200
        let keepWarmTail = 4 * 1_024 * 1_024
        expect(PreparedTorrentAdmissionPolicy.keepWarmTailBytes == keepWarmTail, "the keep warm tail is 4 MiB")
        expect(
            PreparedTorrentAdmissionPolicy.keepWarmTailRange(totalLength: fileLength, headBytes: warmHead)
                == (fileLength - keepWarmTail)...(fileLength - 1),
            "the tail range is the last 4 MiB of the file"
        )
        expect(
            PreparedTorrentAdmissionPolicy.keepWarmTailRange(totalLength: 10 * 1_024 * 1_024, headBytes: warmHead)
                == warmHead...(10 * 1_024 * 1_024 - 1),
            "the tail never re-reads bytes the head already covered"
        )
        expect(
            PreparedTorrentAdmissionPolicy.keepWarmTailRange(totalLength: warmHead, headBytes: warmHead) == nil
                && PreparedTorrentAdmissionPolicy.keepWarmTailRange(totalLength: nil, headBytes: warmHead) == nil
                && PreparedTorrentAdmissionPolicy.keepWarmTailRange(totalLength: fileLength, headBytes: -1) == nil,
            "no tail read when the head covered the file or the size is unknown"
        )

        // tvOS keeps its prepared raw torrent warm under the same window, once per prepared value.
        expect(
            PreparedTorrentAdmissionPolicy.keepsWarmNow(
                warmedRawTorrent: true, alreadyKeptWarm: false, position: 900, duration: 1_000
            ),
            "a warmed raw torrent is kept warm inside the last 100 s"
        )
        expect(
            !PreparedTorrentAdmissionPolicy.keepsWarmNow(
                warmedRawTorrent: true, alreadyKeptWarm: false, position: 899, duration: 1_000
            )
                && !PreparedTorrentAdmissionPolicy.keepsWarmNow(
                    warmedRawTorrent: true, alreadyKeptWarm: true, position: 950, duration: 1_000
                )
                && !PreparedTorrentAdmissionPolicy.keepsWarmNow(
                    warmedRawTorrent: false, alreadyKeptWarm: false, position: 950, duration: 1_000
                ),
            "not before the window, not twice, and never for a value that is not a warmed raw torrent"
        )
        expect(
            PreparedTorrentAdmissionPolicy.keepsWarmNow(
                warmedRawTorrent: true, alreadyKeptWarm: false, position: 300, duration: 0
            )
                && !PreparedTorrentAdmissionPolicy.keepsWarmNow(
                    warmedRawTorrent: true, alreadyKeptWarm: false, position: 299, duration: 0
                ),
            "a durationless stream uses the five minute credits gate"
        )
        expect(
            !PreparedTorrentAdmissionPolicy.keepsWarmNow(
                warmedRawTorrent: true, alreadyKeptWarm: false, position: .nan, duration: 1_000
            )
                && !PreparedTorrentAdmissionPolicy.keepsWarmNow(
                    warmedRawTorrent: true, alreadyKeptWarm: false, position: 950, duration: .infinity
                ),
            "an unusable clock never starts a keep warm"
        )
        print("ALL PASS (\(passed) checks)")
    }
}

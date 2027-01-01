// Standalone strict-concurrency contract for the bounded next-episode preparation scheduler.
//
//   xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
//     -o /tmp/next-episode-preload-policy \
//     app/SourcesShared/NextEpisodePreparationWork.swift \
//     app/SourcesTV/NextEpisodePreloadPolicy.swift \
//     app/Tests/NextEpisodePreloadPolicyTests.swift && /tmp/next-episode-preload-policy

import Foundation

@main
struct NextEpisodePreloadPolicyTests {
    nonisolated(unsafe) private static var passed = 0
    nonisolated(unsafe) private static var failed = 0

    static func main() async {
        preparationClockHonoursBoundaries()
        tickStormIsBounded()
        retriesAreBounded()
        nearCreditsGetsOneFinalAttempt()
        successLatches()
        generationRejectsStaleCompletion()
        warmFailureGetsOneRefresh()
        expiredValueGetsOneCreditsRefresh()
        expiryIsOwnedByTheReadyTarget()
        preparationAndMediaWindows()
        transportWarmEligibilityBoundaries()
        creditsPreemptAnInFlightAttempt()
        lateLookupKeepsItsOwner()
        timedOutAttemptCannotOwnThePolicyForever()
        expiredSuccessCannotPublishWithoutAnotherTick()
        requestTimeoutMatchesThePoolLease()
        preloadNeverAuthorizesProviderWork()
        stickyProviderBudgetCoversMeasuredSettlement()
        delayedTorrentPrepareHonorsInvalidation()
        admittedTorrentPrepareIsNotRemoved()
        rangeWarmupWaitsForCreateSuccess()
        earlyNextKeepsTheRefusedSwarm()
        earlyNextKeepsTheRefusedSwarmWiring()
        await addonFanoutIsBoundedAndRetainsPartialResults()
        await addonResultsRetainInputOrder()
        await hungFirstWindowAdvancesToLaterAddons()
        await boundedRetriesRotateWithoutChangingAccountOrder()
        productionAttemptWiringRotatesEveryRetry()
        stickyAtTailStartsFirstAndRestoresAccountOrder()
        await cancellationStopsSchedulingNewAddons()
        await absoluteDeadlineCancelsTheWrappedOperation()

        print("")
        print(failed == 0 ? "ALL PASS (\(passed) checks)" : "FAILURES: \(failed) of \(passed + failed) checks")
        exit(failed == 0 ? 0 : 1)
    }

    private static func expect(_ condition: Bool, _ message: String) {
        if condition {
            passed += 1
            print("PASS  \(message)")
        } else {
            failed += 1
            print("FAIL  \(message)")
        }
    }

    private static func target(_ generation: Int = 1) -> NextEpisodePreloadPolicy.Target {
        .init(episodeID: "tt-test:1:2", generation: generation)
    }

    @MainActor
    private static func preparationClockHonoursBoundaries() {
        let clock = NextEpisodePreparationClock()
        func due(_ position: Double, _ now: Double, generation: Int = 1) -> Bool {
            clock.claim(generation: generation, position: position, duration: 3689.519, now: now)
        }
        expect(due(1476, 12), "first committed position after a seek arms metadata")
        expect(!due(1476.1, 12.1) && !due(1476.2, 12.2), "video events do not repeat registry checks")
        expect(due(1478, 14), "independent player poll can retry after transient missing authority")
        expect(due(3330, 14.1), "a jump into the media window primes immediately")
        expect(due(3591, 14.2), "a jump to credits gets its own attempt")
        expect(due(3591, 14.3, generation: 2), "replacement load or episode can run immediately")
        expect(clock.first(.registry, generation: 2) && !clock.first(.registry, generation: 2),
               "report a guarded reason only once per generation")
        expect(clock.first(.registry, generation: 3), "a new episode can report a new admission failure")
        let sources = ["app/SourcesTV/TVPlayerView.swift", "app/Sources/PlayerScreen.swift"]
        for path in sources {
            let source = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            let poll = source.components(separatedBy: "private func startStallWatchdog()").last?.components(separatedBy: "\n    }").first ?? ""
            expect(poll.contains("serviceEpisodePreparation(position: currentTime") && poll.contains("assetSanityAttempt.isAccepted(owner:"),
                   "the independent poll can recover a missed preload tick only for an accepted owner")
            expect(source.contains("serviceEpisodePreparation(position: d, accepted: assetSanityAccepted)"),
                   "a real playing sample can still prepare immediately")
            let service = source.components(separatedBy: "private func serviceEpisodePreparation(").last?
                .components(separatedBy: "\n    }").first ?? ""
            expect(service.contains("updateNextVideo(position: position, accepted: accepted)"),
                   "the poll and player samples service the same authorized media buffer")
            let plan = source.components(separatedBy: path.contains("SourcesTV")
                ? "private func preloadNextIfNeeded()" : "private func warmNextIfNeeded()").last?
                .components(separatedBy: "\n    }").first ?? ""
            expect(plan.contains("nextVideo.needsSignedRenewal(") && plan.contains("renewSignedLink")
                   && !plan.contains("nextVideo.sourceExpiry("),
                   "source renewal checks the owned buffered delivery before either player replaces a pick")
            let take = source.components(separatedBy: path.contains("SourcesTV")
                ? "private func play(episode" : "private func takePreparedEpisode(").last?
                .components(separatedBy: "\n    }").first ?? ""
            if path.contains("SourcesTV") {
                expect(take.contains("nextVideo.canUseSource("), "reject a signed link that expired before a manual advance")
            } else {
                expect(take.contains("preparedLinkStillValid") && source.contains("nextVideo.canUseSource("),
                       "admission uses the same signed-link lifetime as the replacement lookup")
                expect(plan.contains("if !attempt.refreshesReadyValue {") &&
                       source.contains("flight.isWaiting || (!preparedLinkStillValid && preparingEpisodeID == videoId"),
                       "Next can join a replacement while its expired predecessor is still retained")
            }
            let buffering = source.components(separatedBy: "private func updateNextVideo(").last?
                .components(separatedBy: "\n    }").first ?? ""
            expect(buffering.contains("AppleCWCard.permitsMediaLocation(") &&
                   buffering.contains("permitsMediaLocation:") && buffering.contains("removePersistedPreparedPick()"),
                   "each player binds redirect checks and retires a contradicted persisted pick")
            expect(buffering.contains("owner.alternateOpening(") && buffering.contains("nextVideo.allowReplacement(")
                   && buffering.contains("held.preparedRemux == nil") && buffering.contains("held.transport == nil"),
                   "retry a direct alternate once without replacing another prepared transport")
            let advance = source.components(separatedBy: path.contains("SourcesTV")
                ? "private func play(episode" : "private func goToEpisode(").last?
                .components(separatedBy: "\n    }").first ?? ""
            expect(plan.contains("nextVideo.conflictingSource("),
                   "a refresh cannot republish a known conflicting selection")
            expect(advance.components(separatedBy: "nextVideo.take(").first?.contains("nextVideo.beginAdvance(") == true
                   && advance.contains(path.contains("SourcesTV") ? "guard !conflictingURLs.contains(url)" : "!conflictingURLs.contains(es.url)"),
                   "cold advance snapshots the conflict before take and rejects the final matching URL")
            let retry = source.components(separatedBy: "private func nextUntriedStream(heard: String?)").last?
                .components(separatedBy: "\n    }").first ?? ""
            expect(retry.contains("nextVideo.rejectedSources(") && retry.contains("!conflictingURLs.contains(url)"),
                   "ordinary hops check the same episode refusal on fresh listings")
            expect(source.contains("nextVideo.clearRejectedSource()"), "a deliberate manual pick clears the refusal")
            if path.contains("SourcesTV") {
                expect(advance.contains("EpisodeRedirectVeto.permits(stream.url, excluding: conflictingURLs)"),
                       "Apple TV rejects the original URL in every recovery ranking")
            } else {
                let detail = (try? String(contentsOfFile: "app/SourcesiOS/iOSDetailView.swift", encoding: .utf8)) ?? ""
                expect(advance.contains("EpisodeRedirectVeto.$resolving.withValue(conflictingURLs)")
                       && detail.components(separatedBy: "EpisodeRedirectVeto.permits($0.url, excluding: EpisodeRedirectVeto.resolving)").count == 3,
                       "both episode resolvers skip a renamed duplicate and keep looking")
            }
            expect(plan.contains("!ConnectivityMonitor.shared.isOffline") && plan.contains("reportPreparationHold(.offline)")
                   && buffering.contains("!ConnectivityMonitor.shared.isOffline"),
                   "offline playback defers both discovery and media without spending a lookup")
            expect(!source.contains("pauseNetworkPrefetch(") && !source.contains("reportPreparationHold(.saving)")
                   && !source.contains("guard !ConnectivityMonitor.shared.networkUse.saving else"),
                   "Save data leaves the playing episode, prepared opening and claimed handoff alone")
            let ready = source.components(separatedBy: path.contains("SourcesTV")
                ? "preloadedSourceOwner = sourceOwner" : "preparedEpisodeChoice = choice").last?
                .components(separatedBy: "\n    }").first ?? ""
            expect(ready.contains("primePreparedOpeningIfCurrent()"),
                   "a late ready selection in the media window does not wait for another player tick")
            let prime = source.components(separatedBy: "private func primePreparedOpeningIfCurrent()").last?
                .components(separatedBy: "\n    }").first ?? ""
            expect(prime.contains("committedLoadToken == owner") && prime.contains("assetSanityAttempt.isAccepted(owner: owner)")
                   && prime.contains("updateNextVideo(position: currentTime, accepted: true)"),
                   "a completion after a switch cannot borrow the previous playhead")
            let reconcile = source.components(separatedBy: "private func refreshIncompleteWatchedClass()").last?
                .components(separatedBy: "\n    }").first ?? ""
            expect(reconcile.contains("assetSanityStartEffectsToken == owner")
                   && reconcile.contains("automaticHistoryDuration(owner: owner) != nil")
                   && reconcile.contains("mountedOrigin != nil") && reconcile.contains("decodedFloor(width:")
                   && reconcile.contains("rememberWatchedSourceClass(seriesKey: key)")
                   && !reconcile.contains("incomingEpisodeChoice") && !reconcile.contains("observedAudioLanguage"),
                   "a late picture rechecks the current release independently of already known audio")
            let pendingOrigin = source.components(separatedBy: "private var canCompleteMissingOrigin:").last?
                .components(separatedBy: "\n    }").first ?? ""
            expect(pendingOrigin.contains("mountedInstallation == nil || mountedOrigin?.installation == mountedInstallation")
                   && pendingOrigin.contains("committedLoadToken == missingOrigin.load")
                   && pendingOrigin.contains("coordinator.player?.activeLoadToken == missingOrigin.load")
                   && pendingOrigin.contains("playbackMutationTarget.stillOwnsCurrentContext(core: core)"),
                   "a late mounted provider can complete its own first frame, never a new load or profile")
            for panel in ["evidence", "resume"] {
                expect(source.contains("launchEvidence = (\(panel), owner)\n                if canCompleteMissingOrigin { refreshIncompleteWatchedClass() }"),
                       "repair the accepted release even when the exact panel arrived before the refresh")
            }
            expect(source.contains("reportPreparationHold(.release)\n            refreshIncompleteWatchedClass()"),
                   "retry missing evidence without spending an add-on attempt")
        }
    }

    private static func preloadNeverAuthorizesProviderWork() {
        do {
            let tv = try String(contentsOfFile: "app/SourcesTV/TVPlayerView.swift", encoding: .utf8)
            func body(_ signature: String) -> String {
                guard let start = tv.range(of: signature),
                      let end = tv.range(of: "\n    }", range: start.upperBound..<tv.endIndex) else { return "" }
                return String(tv[start.upperBound..<end.lowerBound])
            }
            let preload = body("private nonisolated static func resolvePreloadedEpisode(")
            expect(!preload.isEmpty && !preload.contains("DebridCoordinator")
                && !preload.contains(".playableURL") && !preload.contains("resolvedPlaybackRef("),
                "no cached hash, direct link, raw torrent or NZB can open a provider during preload")
            expect(preload.contains("StreamRanking.rankedCandidates(")
                && preload.contains("debridCachedHashes: debridCachedHashes")
                && preload.contains("guard let selection = EpisodePreparationSelection(candidate)")
                && preload.contains("else { return nil }"),
                "use the existing cache snapshot for rank and never replace a denied winner")
            for name in ["warmNextIfReady()", "keepPreparedTorrentWarmIfDue()",
                         "refreshPreparedTransportIfDue()", "armBingePrefetchIfEligible(position: Double)"] {
                let text = body("private func " + name)
                let firstIO = ["PlayerMediaRequestIdentity.warmRequest(", "mpv.armBingePrefetch(",
                               "preparePreloadedTorrent(", "prepareRemuxTransport("]
                    .compactMap { text.range(of: $0)?.lowerBound }.min()
                let gate = text.range(of: "selection.speculativeURL == ")?.lowerBound
                expect(gate.map { position in firstIO.map { position < $0 } ?? false } ?? false,
                       "TV checks speculative admission before \(name)")
            }
            let video = body("private func updateNextVideo(position: Double, accepted: Bool)")
            expect(video.contains("preloadPolicy.isReady(for:") && !video.contains("warmedID")
                    && !video.contains("speculativeURL"),
                   "approved buffer relies on ready selection, independent of the unused legacy warmer")
            let prepare = body("private func preloadNextIfNeeded()")
            expect(prepare.contains("PreparedEpisodeAttemptPolicy.needsNewSelection("),
                   "replace a selection that cannot last through the end before fetching media")
            if let decision = prepare.range(of: ".evaluate("), let registries = prepare.range(of: "EpisodeSourceOwner("),
               let proof = prepare.range(of: "guard ownsWatchedRelease else"),
               let successor = prepare.range(of: "guard WatchedRelease.isSuccessor(") {
                expect(decision.lowerBound < registries.lowerBound && decision.lowerBound < proof.lowerBound &&
                       proof.lowerBound < successor.lowerBound &&
                       prepare.contains("route: automaticEpisodeRoute") && !prepare.contains("allEpisodes.map"),
                       "idle TV clock ticks do not rebuild provider registries or walk the catalogue")
            } else { expect(false, "owned attempt still checks registries and successor") }
            expect(prepare.contains("if completion == .ready, let selected"),
                   "TV publication requires a ready completion, including the deadline check")
            expect(body("private func play(episode").contains("resolvedPlaybackRef("),
                   "actual episode playback retains its provider resolver")
        } catch {
            expect(false, "production tvOS preparation source can be read")
        }
    }

    private static func tickStormIsBounded() {
        var policy = NextEpisodePreloadPolicy()
        var launches = 0
        var now = 0.0
        for _ in 0..<2_400 {
            if let attempt = policy.evaluate(
                target: target(), position: 1_000, duration: 2_000, now: now
            ) {
                launches += 1
                _ = policy.complete(attempt, success: false, now: now)
            }
            now += 0.25
        }
        expect(launches == NextEpisodePreloadPolicy.maxRegularAttempts,
               "2,400 player ticks launch only the three bounded regular attempts")
    }

    private static func retriesAreBounded() {
        var policy = NextEpisodePreloadPolicy()
        var now = 0.0
        var launches: [NextEpisodePreloadPolicy.Attempt] = []
        while now < 1_000 {
            if let attempt = policy.evaluate(
                target: target(), position: 1_000, duration: 2_000, now: now
            ) {
                launches.append(attempt)
                _ = policy.complete(attempt, success: false, now: now)
            }
            now += 1
        }
        expect(launches.count == 3, "ordinary failures stop after a finite retry budget")
        expect(launches.allSatisfy { $0.kind == .regular },
               "ordinary retries do not consume the separate credits attempt")
    }

    private static func nearCreditsGetsOneFinalAttempt() {
        var policy = NextEpisodePreloadPolicy()
        let first = policy.evaluate(target: target(), position: 1_000, duration: 2_000, now: 0)
        expect(first?.kind == .regular, "the halfway attempt remains the first attempt")
        if let first { _ = policy.complete(first, success: false, now: 0) }

        let final = policy.evaluate(target: target(), position: 1_910, duration: 2_000, now: 1)
        expect(final?.kind == .nearCredits, "the credits window gets a final attempt before auto-advance")
        if let final { _ = policy.complete(final, success: false, now: 1) }

        var laterLaunches = 0
        for tick in 0..<1_000 {
            if policy.evaluate(
                target: target(), position: 1_950, duration: 2_000, now: 2 + Double(tick) * 0.25
            ) != nil {
                laterLaunches += 1
            }
        }
        expect(laterLaunches == 0, "the final credits attempt cannot turn into a per-tick loop")
    }

    private static func successLatches() {
        var policy = NextEpisodePreloadPolicy()
        let attempt = policy.evaluate(target: target(), position: 1_000, duration: 2_000, now: 0)
        if let attempt { _ = policy.complete(attempt, success: true, now: 0) }
        var laterLaunches = 0
        for tick in 0..<2_000 {
            if policy.evaluate(
                target: target(), position: 1_999, duration: 2_000, now: Double(tick) * 0.25
            ) != nil {
                laterLaunches += 1
            }
        }
        expect(policy.isReady(for: target()), "a successful next episode stays ready")
        expect(laterLaunches == 0, "a successful preload remains latched across every later tick")
    }

    private static func generationRejectsStaleCompletion() {
        var policy = NextEpisodePreloadPolicy()
        let old = policy.evaluate(target: target(1), position: 1_000, duration: 2_000, now: 0)!
        let replacement = policy.evaluate(target: target(2), position: 1_000, duration: 2_000, now: 1)!
        expect(policy.complete(old, success: true, now: 2) == .stale,
               "an old generation cannot publish a ready source")
        expect(policy.accepts(replacement), "the replacement generation keeps ownership")
    }

    private static func warmFailureGetsOneRefresh() {
        var policy = NextEpisodePreloadPolicy()
        let first = policy.evaluate(target: target(), position: 1_000, duration: 2_000, now: 0)!
        _ = policy.complete(first, success: true, now: 0)
        expect(policy.warmFailed(for: target()), "a failed ranged warm-up reopens preparation")
        let refresh = policy.evaluate(target: target(), position: 1_920, duration: 2_000, now: 1)
        expect(refresh?.kind == .nearCredits, "an expired ready URL is refreshed in the credits window")
        if let refresh { _ = policy.complete(refresh, success: false, now: 1) }
        expect(!policy.warmFailed(for: target()), "the refresh path is one-shot")
    }

    /// A value older than thirty minutes (the viewer paused, the box slept) is never consumed. Its replacement is
    /// prepared once, in the final six minutes, so a long pause costs one attempt per expiry
    /// rather than an attempt per tick.
    private static func expiredValueGetsOneCreditsRefresh() {
        var policy = NextEpisodePreloadPolicy()
        let first = policy.evaluate(target: target(), position: 1_000, duration: 2_000, now: 0)!
        _ = policy.complete(first, success: true, now: 0)
        expect(policy.preparedValueExpired(for: target()), "an expired ready value reopens preparation")
        expect(!policy.isReady(for: target()), "an expired value no longer reads as ready")
        var earlyLaunches = 0
        for tick in 0..<400 {
            if policy.evaluate(target: target(), position: 1_200, duration: 2_000, now: 1 + Double(tick) * 0.25) != nil {
                earlyLaunches += 1
            }
        }
        expect(earlyLaunches == 0, "mid-episode ticks after an expiry do not start a fetch storm")
        expect(policy.evaluate(target: target(), position: 1_639, duration: 2_000, now: 199) == nil,
               "expired pick waits until six minutes remain")
        let refresh = policy.evaluate(target: target(), position: 1_640, duration: 2_000, now: 200)
        expect(refresh?.kind == .nearCredits, "expired pick gets one replacement with six minutes remaining")
        var repeated = 0
        // Ticks while the refresh is in flight (inside its own deadline), then after it has timed out.
        for tick in 0..<40 {
            if policy.evaluate(target: target(), position: 1_950, duration: 2_000, now: 201 + Double(tick) * 0.25) != nil {
                repeated += 1
            }
        }
        if let refresh {
            expect(policy.complete(refresh, success: true, now: 212) == .ready, "the refresh can complete")
        }
        expect(repeated == 0, "the refresh is one attempt, not a per-tick loop")
        expect(policy.isReady(for: target()), "the refreshed value is ready again")
        var signed = policy
        expect(signed.preparedValueExpired(for: target(), renewSignedLink: true),
               "a short link issued during an age refresh can still be renewed close to handoff")
        let last = signed.evaluate(target: target(), position: 1_850, duration: 2_000, now: 413)
        if let last { _ = signed.complete(last, success: true, now: 424) }
        expect(last?.kind == .nearCredits && signed.isReady(for: target()) &&
               !signed.preparedValueExpired(for: target(), renewSignedLink: true),
               "a repeated short link cannot keep launching new requests")
        expect(policy.preparedValueExpired(for: target()),
               "a refreshed value that expires again reopens exactly one more attempt")
        let second = policy.evaluate(target: target(), position: 1_960, duration: 2_000, now: 2_100)
        expect(second?.kind == .nearCredits, "a second expiry in the credits window prepares once more")
    }

    private static func expiryIsOwnedByTheReadyTarget() {
        var policy = NextEpisodePreloadPolicy()
        expect(!policy.preparedValueExpired(for: target()), "nothing ready, nothing to expire")
        let attempt = policy.evaluate(target: target(), position: 1_000, duration: 2_000, now: 0)!
        expect(!policy.preparedValueExpired(for: target()), "an attempt in flight is not an expired value")
        _ = policy.complete(attempt, success: true, now: 0)
        expect(!policy.preparedValueExpired(for: target(2)), "another generation cannot expire this value")
        expect(policy.isReady(for: target()), "a refused expiry leaves the ready value alone")
    }

    /// Early ranking and late file I/O are independent.
    private static func preparationAndMediaWindows() {
        expect(NextEpisodePreloadPolicy.halfwayFraction == 0.4, "preparation starts at forty percent")
        var early = NextEpisodePreloadPolicy()
        expect(early.evaluate(target: target(), position: 3_999, duration: 10_000, now: 0) == nil,
               "nothing is prepared just before forty percent")
        var short = NextEpisodePreloadPolicy()
        expect(short.evaluate(target: target(), position: 120, duration: 480, now: 0) != nil,
               "an eight-minute episode can start preparing with six minutes to go")
        var atGate = NextEpisodePreloadPolicy()
        expect(atGate.evaluate(target: target(), position: 4_000, duration: 10_000, now: 0)?.kind == .regular,
               "preparation starts at forty percent")
    }

    private static func transportWarmEligibilityBoundaries() {
        for (position, duration, allowed) in [
            (7_500.0, 10_000.0, false), (639.999, 1_000, false), (640, 1_000, true),
            (240, 600, true), (0, 180, false), (1, 180, true),
            (301, 0, false), (1_000, 1_000, false), (1_001, 1_000, false)
        ] {
            expect(NextEpisodePreloadPolicy.isTransportWarmEligible(position: position, duration: duration) == allowed,
                   "only playing within the final six minutes at \(position)/\(duration)")
        }
        let invalidPairs: [(position: Double, duration: Double)] = [
            (-0.001, 1_000),
            (100, -0.001),
            (.nan, 1_000),
            (100, .nan),
            (.infinity, 1_000),
            (100, .infinity)
        ]
        expect(
            invalidPairs.allSatisfy {
                !NextEpisodePreloadPolicy.isTransportWarmEligible(
                    position: $0.position, duration: $0.duration
                )
            },
            "invalid positions and durations cannot start a transport warm-up"
        )
    }

    private static func creditsPreemptAnInFlightAttempt() {
        var policy = NextEpisodePreloadPolicy()
        let halfway = policy.evaluate(
            target: target(), position: 1_000, duration: 2_000, now: 0
        )!
        let credits = policy.evaluate(
            target: target(), position: 1_910, duration: 2_000, now: 1
        )
        expect(credits?.kind == .nearCredits, "credits preempt a slow halfway owner")
        expect(policy.complete(halfway, success: true, now: 2) == .stale,
               "the preempted halfway owner cannot publish late")
    }

    private static func lateLookupKeepsItsOwner() {
        for start in [1_899.0, 1_971.0] {
            var policy = NextEpisodePreloadPolicy()
            let first = policy.evaluate(target: target(), position: start, duration: 2_000, now: 0)!
            for second in 1...9 {
                let next = policy.evaluate(target: target(), position: start + Double(second),
                                           duration: 2_000, now: Double(second))
                expect(next == nil && policy.accepts(first),
                       "starting with \(Int(2_000 - start))s left keeps the same lookup through credits")
            }
            expect(policy.complete(first, success: true, now: 10) == .ready,
                   "the late response prepares the next episode without a cold search")
        }
        var failed = NextEpisodePreloadPolicy()
        let initial = failed.evaluate(target: target(), position: 1_971, duration: 2_000, now: 0)!
        _ = failed.complete(initial, success: false, now: 6)
        let final = failed.evaluate(target: target(), position: 1_978, duration: 2_000, now: 7)
        expect(final?.kind == .nearCredits, "a late failure still has the reserved final attempt")

        var hung = NextEpisodePreloadPolicy()
        let blocked = hung.evaluate(target: target(), position: 1_907, duration: 2_000, now: 0)!
        let retry = hung.evaluate(target: target(), position: 1_957, duration: 2_000, now: blocked.deadline)
        expect(retry?.kind == .nearCredits && !hung.accepts(blocked),
               "the late lookup still loses ownership at the absolute deadline")
    }

    private static func timedOutAttemptCannotOwnThePolicyForever() {
        var policy = NextEpisodePreloadPolicy()
        let first = policy.evaluate(
            target: target(), position: 1_000, duration: 2_000, now: 0
        )!
        expect(
            policy.evaluate(
                target: target(), position: 1_000, duration: 2_000,
                now: first.deadline - 0.01
            ) == nil,
            "an in-flight attempt keeps ownership until its bounded deadline"
        )
        let replacement = policy.evaluate(
            target: target(), position: 1_000, duration: 2_000,
            now: first.deadline
        )
        expect(replacement?.sequence != first.sequence,
               "a timed-out attempt is replaced instead of blocking through EOF")
    }

    private static func expiredSuccessCannotPublishWithoutAnotherTick() {
        for lateness in [0.0, 0.25] {
            var policy = NextEpisodePreloadPolicy()
            let attempt = policy.evaluate(target: target(), position: 1_000, duration: 2_000, now: 0)!
            let completion = policy.complete(attempt, success: true, now: attempt.deadline + lateness)
            expect(completion != .ready && !policy.isReady(for: target()) && policy.activeAttempt == nil,
                   "a successful response at or after expiry cannot publish without a replacement tick")
            expect(policy.evaluate(target: target(), position: 1_000, duration: 2_000,
                                   now: attempt.deadline + 61) != nil,
                   "late metadata cannot block the next bounded TV attempt")
        }
        var timely = NextEpisodePreloadPolicy()
        let attempt = timely.evaluate(target: target(), position: 1_000, duration: 2_000, now: 0)!
        expect(timely.complete(attempt, success: true, now: attempt.deadline - 0.01) == .ready,
               "metadata completed just before expiry still latches")
    }

    private static func requestTimeoutMatchesThePoolLease() {
        expect(
            NextEpisodePreloadPolicy.requestTimeout(
                addon: "Debridio", wantedAddon: "debridio"
            ) == NextEpisodePreloadPolicy.stickyAddonRequestTimeout,
            "the remembered add-on gets the sticky request timeout case-insensitively"
        )
        expect(
            NextEpisodePreloadPolicy.requestTimeout(
                addon: "Cinemeta", wantedAddon: "Debridio"
            ) == NextEpisodePreloadPolicy.addonRequestTimeout,
            "other add-ons keep the ordinary bounded request timeout"
        )
    }

    private static func stickyProviderBudgetCoversMeasuredSettlement() {
        expect(
            NextEpisodePreloadPolicy.stickyAddonRequestTimeout >= 12,
            "the sticky provider timeout covers the measured 9-12 second settlement tail"
        )
        expect(
            NextEpisodePreloadPolicy.stickyAddonRequestTimeout
                < NextEpisodePreloadPolicy.addonFetchBudget,
            "the sticky provider remains bounded by the whole add-on batch"
        )
        expect(
            NextEpisodePreloadPolicy.addonFetchBudget
                < NextEpisodePreloadPolicy.attemptTimeout,
            "the add-on batch leaves time for ranking and resolution before the attempt deadline"
        )
        expect(
            NextEpisodePreloadPolicy.attemptTimeout
                - NextEpisodePreloadPolicy.addonFetchBudget
                >= NextEpisodePreloadPolicy.minimumResolutionBudget,
            "the post-settlement budget covers cache check plus playback-link resolution"
        )
    }

    private static func delayedTorrentPrepareHonorsInvalidation() {
        let lease = NextEpisodeTorrentPreparationLease(
            target: target(),
            hash: String(repeating: "a", count: 40)
        )
        expect(lease.abandon(), "invalidation owns the active torrent preparation")
        expect(lease.requiresCleanupAfterCompletion,
               "a delayed create completion remains obligated to remove the engine")
        expect(!lease.adopt(), "an abandoned preparation cannot be adopted later")
    }

    private static func admittedTorrentPrepareIsNotRemoved() {
        let lease = NextEpisodeTorrentPreparationLease(
            target: target(),
            hash: String(repeating: "b", count: 40)
        )
        expect(lease.markCreateSucceeded(), "tracker-aware create marks the owned engine ready")
        expect(lease.adopt(), "successful load admission adopts the prepared engine")
        expect(!lease.requiresCleanupAfterCompletion,
               "an adopted engine survives its delayed prepare completion")
        expect(!lease.abandon(), "an adopted engine cannot be abandoned by stale cleanup")
    }

    private static func earlyNextKeepsTheRefusedSwarm() {
        typealias R = RefusedTorrentRetention
        let hash = String(repeating: "c", count: 40)
        let other = String(repeating: "d", count: 40)
        expect(R.retainedHash(preparedEpisodeID: "e2", targetEpisodeID: "e2", sameChoice: true, isRawTorrent: true,
                              keepsInstantSource: false, hash: hash.uppercased()) == hash,
               "a refused raw torrent for the same episode and choice is held, by its lowercase hash")
        expect(R.retainedHash(preparedEpisodeID: "e3", targetEpisodeID: "e2", sameChoice: true, isRawTorrent: true,
                              keepsInstantSource: false, hash: hash) == nil,
               "a preparation for another episode is not held")
        expect(R.retainedHash(preparedEpisodeID: "e2", targetEpisodeID: "e2", sameChoice: false, isRawTorrent: true,
                              keepsInstantSource: false, hash: hash) == nil,
               "a preparation under another continuity choice is not held")
        expect(R.retainedHash(preparedEpisodeID: "e2", targetEpisodeID: "e2", sameChoice: true, isRawTorrent: false,
                              keepsInstantSource: false, hash: hash) == nil,
               "a debrid or direct preparation has no engine to hold")
        expect(R.retainedHash(preparedEpisodeID: "e2", targetEpisodeID: "e2", sameChoice: true, isRawTorrent: true,
                              keepsInstantSource: true, hash: hash) == nil,
               "an instant-source binge never plays a raw torrent, so nothing is held")
        expect(R.retainedHash(preparedEpisodeID: nil, targetEpisodeID: "e2", sameChoice: true, isRawTorrent: true,
                              keepsInstantSource: false, hash: hash) == nil,
               "no preparation, nothing held")
        expect(R.removableHashes([hash, other], current: nil, held: hash) == [other],
               "cleanup skips the held engine")
        expect(R.removableHashes([hash, other], current: other.uppercased(), held: nil) == [hash],
               "cleanup skips the playing engine")
        expect(R.removableHashes([hash], current: nil, held: nil) == [hash],
               "with nothing held or playing, cleanup removes the abandoned preparation")
        expect(!R.closesHeld(hash, keeping: hash.uppercased(), current: nil),
               "a cold pick of the same raw torrent keeps the held engine")
        expect(R.closesHeld(hash, keeping: other, current: other),
               "a cold pick of another raw torrent removes the held engine")
        expect(R.closesHeld(hash, keeping: nil, current: nil),
               "a debrid pick, a failure or leaving removes the held engine")
        expect(!R.closesHeld(hash, keeping: nil, current: hash),
               "the engine still playing (a season pack shares one hash) is never removed here")
    }

    /// LC-4: an early Next refuses a raw-torrent preparation that has not warmed yet and resolves cold. The cold
    /// pick is usually the same hash, so the refused engine stays up until that pick is known instead of being
    /// removed and created again with no peers. It is removed once the pick differs, the advance ends without
    /// issuing, a later advance replaces it, or the viewer leaves.
    private static func earlyNextKeepsTheRefusedSwarmWiring() {
        guard let player = try? String(contentsOfFile: "app/SourcesTV/TVPlayerView.swift", encoding: .utf8) else {
            expect(false, "production tvOS player source can be read")
            return
        }
        func body(_ start: String, _ end: String = "\n    private func ") -> String {
            guard player.contains(start) else { return "" }
            return player.components(separatedBy: start).last!.components(separatedBy: end).first!
        }
        let advance = body("private func play(episode v: CoreVideo", "/// FIRST-FRAME COMMIT")
        let invalidation = advance.range(of: "invalidateNextEpisodePreparation(reason: \"episode switch\"")
        let retention = advance.range(of: "holdRefusedPreparedTorrent(RefusedTorrentRetention.retainedHash(")
        expect(retention != nil && invalidation != nil && retention!.lowerBound < invalidation!.lowerBound,
               "a refused same-target raw torrent is held before the preparation is invalidated")
        expect(body("private func abandonPreparedTorrentEngine").contains("RefusedTorrentRetention.removableHashes(")
               && !body("private func abandonPreparedTorrentEngine").contains("for hash in hashes where hash != currentTorrentHash {"),
               "invalidation never removes the held hash or the playing engine")
        let prepare = body("private func preparePreloadedTorrent(")
        expect(!prepare.contains("if currentTorrentHash != hash { closeTorrent(hash: hash) }")
               && !prepare.contains("if old.hash != currentTorrentHash { closeTorrent(hash: old.hash) }")
               && prepare.components(separatedBy: "RefusedTorrentRetention.removableHashes(").count - 1 == 3,
               "a late create completion of the refused preparation keeps the held engine")
        let cold = advance.components(separatedBy: "episodeResolutionTask = Task { @MainActor in").last ?? ""
        expect(cold.contains("defer { releaseRefusedPreparedTorrent(keeping: nil, generation: episodeGeneration) }"),
               "a cold advance that ends without issuing removes the held engine")
        expect(cold.contains("releaseRefusedPreparedTorrent(\n                        keeping: selected.ref == nil && s.isTorrent ? s.infoHash : nil,\n                        generation: episodeGeneration\n                    )"),
               "the cold pick keeps the held engine only when it is the same raw torrent")
        expect(body("private func leavePlayback()").contains("releaseRefusedPreparedTorrent(keeping: nil, generation: nil)"),
               "leaving playback removes the held engine")
    }

    private static func rangeWarmupWaitsForCreateSuccess() {
        let lease = NextEpisodeTorrentPreparationLease(
            target: target(),
            hash: String(repeating: "c", count: 40)
        )
        expect(!lease.canStartRangeWarmup,
               "a raw torrent cannot issue its ranged file GET before create succeeds")
        expect(!lease.adopt(),
               "an engine whose tracker-aware create has not succeeded cannot be adopted")
        expect(lease.markCreateSucceeded(),
               "a successful tracker-aware create advances the lease")
        expect(lease.canStartRangeWarmup,
               "the ranged file GET becomes eligible only after create success")
    }

    private actor ConcurrencyCounter {
        private(set) var active = 0
        private(set) var maximum = 0
        private(set) var started: [Int] = []

        func begin(_ value: Int) {
            active += 1
            maximum = max(maximum, active)
            started.append(value)
        }

        func end() {
            active -= 1
        }

        func snapshot() -> (maximum: Int, started: [Int]) {
            (maximum, started)
        }
    }

    /// Holds real pool operations behind cancellation-safe continuations. The
    /// driver releases one admitted input and then waits for its replacement,
    /// so retry coverage never depends on wall-clock timeout throughput.
    private actor ControlledOperationGate {
        private var closed = false
        private var waiting: [Int: CheckedContinuation<Int?, Never>] = [:]
        private var started: [Int] = []
        private var active = 0
        private var maximum = 0
        private var startWaiters: [(Int, CheckedContinuation<Bool, Never>)] = []

        func wait(for value: Int) async -> Int? {
            await withTaskCancellationHandler(operation: {
                await withCheckedContinuation { (continuation: CheckedContinuation<Int?, Never>) in
                    guard !closed else {
                        continuation.resume(returning: nil)
                        return
                    }
                    waiting[value] = continuation
                    started.append(value)
                    active += 1
                    maximum = max(maximum, active)
                    resumeReadyStartWaiters()
                }
            }, onCancel: {
                Task { await self.close() }
            })
        }

        @discardableResult
        func release(value: Int, result: Int?) -> Bool {
            guard let continuation = waiting.removeValue(forKey: value) else {
                return false
            }
            continuation.resume(returning: result)
            return true
        }

        func end() {
            active = max(0, active - 1)
        }

        func waitForStarted(_ count: Int) async -> Bool {
            guard !closed else { return false }
            guard started.count < count else { return true }
            return await withCheckedContinuation { continuation in
                if closed {
                    continuation.resume(returning: false)
                } else {
                    startWaiters.append((count, continuation))
                }
            }
        }

        func close() {
            guard !closed else { return }
            closed = true
            let continuations = waiting.values
            waiting.removeAll()
            for continuation in continuations {
                continuation.resume(returning: nil)
            }
            let waiters = startWaiters
            startWaiters.removeAll()
            for (_, continuation) in waiters {
                continuation.resume(returning: false)
            }
        }

        func snapshot() -> (started: [Int], maximum: Int) {
            (started, maximum)
        }

        private func resumeReadyStartWaiters() {
            let ready = startWaiters.filter { started.count >= $0.0 }
            startWaiters.removeAll { started.count >= $0.0 }
            for (_, continuation) in ready {
                continuation.resume(returning: true)
            }
        }
    }

    private struct ControlledAttemptReport: Sendable {
        let results: [Int?]
        let started: [Int]
        let maximum: Int
        let healthy: Bool
    }

    private static func controlledRetryAttempt(
        order: [Int],
        limit: Int
    ) async -> ControlledAttemptReport {
        let gate = ControlledOperationGate()
        let worker = Task<[Int?], Never> {
            let results: [Int?] = await BoundedPreloadWorkPool.map(
                order,
                limit: limit,
                timeoutNanoseconds: 5_000_000_000,
                operationTimeoutNanoseconds: nil
            ) { value in
                let result = await gate.wait(for: value)
                await gate.end()
                return result
            }
            await gate.close()
            return results
        }
        let watchdog = Task<Void, Never> {
            try? await Task<Never, Never>.sleep(nanoseconds: 5_000_000_000)
            await gate.close()
        }

        var healthy = await gate.waitForStarted(limit)
        if healthy {
            for index in 0..<20 {
                let value = order[index]
                let result = (value == 23 || value == 37) ? value : nil
                guard await gate.release(value: value, result: result) else {
                    healthy = false
                    break
                }
                guard await gate.waitForStarted(limit + index + 1) else {
                    healthy = false
                    break
                }
            }
        }

        worker.cancel()
        await gate.close()
        let results = await worker.value
        watchdog.cancel()
        let snapshot = await gate.snapshot()
        return ControlledAttemptReport(
            results: results,
            started: snapshot.started,
            maximum: snapshot.maximum,
            healthy: healthy
        )
    }

    private static func addonFanoutIsBoundedAndRetainsPartialResults() async {
        let gate = TimedOperationGate()
        let worker = Task<[Int?], Never> {
            let results: [Int?] = await BoundedPreloadWorkPool.map(
                Array(0..<50),
                limit: 5,
                timeoutNanoseconds: 1_000_000_000
            ) { value in
                if value < 5 { return await gate.finishImmediately(value) }
                let result = await gate.wait(for: value)
                await gate.end(value)
                return result
            }
            await gate.close()
            return results
        }
        let watchdog = Task<Void, Never> {
            do {
                try await Task<Never, Never>.sleep(nanoseconds: 3_000_000_000)
            } catch {
                return
            }
            await gate.markWatchdogFired()
        }

        // A second full window can be admitted only after the real collector has
        // stored all five immediate results. Hold that window until its deadline,
        // rather than assuming relative sleep durations establish completion order.
        let replacementWindowRegistered = await gate.waitForStarted(10)
        let results = await worker.value
        watchdog.cancel()
        await watchdog.value
        let snapshot = await gate.snapshot()
        expect(replacementWindowRegistered && !snapshot.watchdogFired,
               "partial-result fixture reaches its held replacement window before the watchdog")
        expect(snapshot.maximum <= 5,
               "fifty add-ons never exceed the five-request sliding window")
        expect(results.prefix(5).compactMap { $0 } == Array(0..<5),
               "fast completed add-ons survive the attempt deadline")
        expect(results.dropFirst(5).allSatisfy { $0 == nil },
               "unfinished add-ons do not fabricate results after the deadline")
        expect(snapshot.waitingCount == 0 && snapshot.active == 0
            && Set(snapshot.ended) == Set(snapshot.started),
               "the partial-result deadline retires every held operation without leaked continuations")
    }

    private static func addonResultsRetainInputOrder() async {
        let results = await BoundedPreloadWorkPool.map(
            Array(0..<12),
            limit: 4,
            timeoutNanoseconds: 1_000_000_000
        ) { value in
            try? await Task<Never, Never>.sleep(
                nanoseconds: UInt64(12 - value) * 1_000_000
            )
            return "addon-\(value)"
        }
        expect(
            results.compactMap { $0 } == (0..<12).map { "addon-\($0)" },
            "out-of-order completions are reassembled in account add-on order"
        )
    }

    /// Holds the first five real pool operations behind cancellation-safe
    /// continuations. Each per-input timeout retires only its own operation;
    /// the replacement admission is therefore driven by production timer
    /// cancellation rather than a competing sleep-duration assumption.
    private actor TimedOperationGate {
        private var closed = false
        private var cancelled: Set<Int> = []
        private var waiting: [Int: CheckedContinuation<Int?, Never>] = [:]
        private var started: [Int] = []
        private var ended: [Int] = []
        private var activeValues: Set<Int> = []
        private var active = 0
        private var maximum = 0
        private var watchdogFired = false
        private var startWaiters: [(Int, CheckedContinuation<Bool, Never>)] = []

        func wait(for value: Int) async -> Int? {
            await withTaskCancellationHandler(operation: {
                await withCheckedContinuation { (continuation: CheckedContinuation<Int?, Never>) in
                    guard !closed, !cancelled.contains(value), !Task.isCancelled else {
                        continuation.resume(returning: nil)
                        return
                    }
                    waiting[value] = continuation
                    activeValues.insert(value)
                    started.append(value)
                    active += 1
                    maximum = max(maximum, active)
                    resumeReadyStartWaiters()
                }
            }, onCancel: {
                Task { await self.cancel(value) }
            })
        }

        func cancel(_ value: Int) {
            cancelled.insert(value)
            guard let continuation = waiting.removeValue(forKey: value) else { return }
            continuation.resume(returning: nil)
        }

        func finishImmediately(_ value: Int) -> Int {
            activeValues.insert(value)
            started.append(value)
            active += 1
            maximum = max(maximum, active)
            active -= 1
            activeValues.remove(value)
            ended.append(value)
            resumeReadyStartWaiters()
            return value
        }

        func end(_ value: Int) {
            guard activeValues.remove(value) != nil else { return }
            active = max(0, active - 1)
            ended.append(value)
        }

        func waitForStarted(_ count: Int) async -> Bool {
            guard started.count < count else { return true }
            guard !closed else { return false }
            return await withCheckedContinuation { continuation in
                if closed {
                    continuation.resume(returning: false)
                } else {
                    startWaiters.append((count, continuation))
                }
            }
        }

        func markWatchdogFired() {
            watchdogFired = true
            close()
        }

        func close() {
            guard !closed else { return }
            closed = true
            let continuations = waiting.values
            waiting.removeAll()
            for continuation in continuations {
                continuation.resume(returning: nil)
            }
            let waiters = startWaiters
            startWaiters.removeAll()
            for (_, continuation) in waiters {
                continuation.resume(returning: false)
            }
        }

        func snapshot() -> (
            started: [Int],
            ended: [Int],
            maximum: Int,
            waitingCount: Int,
            active: Int,
            watchdogFired: Bool
        ) {
            (started, ended, maximum, waiting.count, activeValues.count, watchdogFired)
        }

        private func resumeReadyStartWaiters() {
            let ready = startWaiters.filter { started.count >= $0.0 }
            startWaiters.removeAll { started.count >= $0.0 }
            for (_, continuation) in ready {
                continuation.resume(returning: true)
            }
        }
    }

    private struct TimedAttemptReport: Sendable {
        let results: [Int?]
        let started: [Int]
        let ended: [Int]
        let maximum: Int
        let waitingCount: Int
        let active: Int
        let healthy: Bool
    }

    private static func hungFirstWindowAdvancesToLaterAddons() async {
        let report = await runTimedWindow()
        expect(report.healthy,
               "timed add-on fixture reaches replacement admission before its watchdog")
        expect(report.maximum <= 5,
               "timed add-on slices never exceed the five-request window")
        expect(report.started.contains(5),
               "five hung account-leading add-ons do not block the next provider")
        expect(report.results.indices.contains(5) && report.results[5] == 5,
               "a later working add-on survives after the hung first window")
        expect(
            report.results.prefix(5).allSatisfy { $0 == nil }
                && report.waitingCount == 0
                && report.active == 0,
            "the timer retires held work without leaked continuations or active operations"
        )
    }

    private static func runTimedWindow() async -> TimedAttemptReport {
        let gate = TimedOperationGate()
        let worker = Task<[Int?], Never> {
            let results = await BoundedPreloadWorkPool.map(
                Array(0..<12),
                limit: 5,
                timeoutNanoseconds: 1_000_000_000,
                operationTimeoutFor: { value in
                    value < 5 ? 40_000_000 : nil
                }
            ) { value in
                if value < 5 {
                    let result = await gate.wait(for: value)
                    await gate.end(value)
                    return result
                }
                return await gate.finishImmediately(value)
            }
            await gate.close()
            return results
        }
        let watchdog = Task<Void, Never> {
            do {
                try await Task<Never, Never>.sleep(nanoseconds: 3_000_000_000)
            } catch {
                return
            }
            await gate.markWatchdogFired()
        }

        let initialWindowRegistered = await gate.waitForStarted(5)
        let results = await worker.value
        watchdog.cancel()
        let snapshot = await gate.snapshot()
        return TimedAttemptReport(
            results: results,
            started: snapshot.started,
            ended: snapshot.ended,
            maximum: snapshot.maximum,
            waitingCount: snapshot.waitingCount,
            active: snapshot.active,
            healthy: initialWindowRegistered && !snapshot.watchdogFired
        )
    }

    private static func boundedRetriesRotateWithoutChangingAccountOrder() async {
        let limit = NextEpisodePreloadPolicy.addonConcurrencyLimit
        let order1 = PreloadProviderRotation.order(
            count: 50,
            attemptSequence: 1,
            stride: NextEpisodePreloadPolicy.providerRotationStride
        )
        let order2 = PreloadProviderRotation.order(
            count: 50,
            attemptSequence: 2,
            stride: NextEpisodePreloadPolicy.providerRotationStride
        )
        let first = await controlledRetryAttempt(order: order1, limit: limit)
        let second = await controlledRetryAttempt(order: order2, limit: limit)
        let restored = PreloadProviderRotation.restoreOriginalOrder(
            second.results,
            order: order2,
            count: 50
        ).compactMap { $0 }

        expect(
            first.healthy && first.started.count == 25,
            "attempt 1 reaches every controlled replacement admission"
        )
        expect(
            second.healthy && second.started.count == 25,
            "attempt 2 reaches every controlled replacement admission"
        )
        expect(!first.started.contains(37),
               "the working provider is beyond the first bounded attempt window")
        expect(second.started.contains(37),
               "a bounded retry rotates far enough to attempt the later provider")
        expect(restored == [23, 37],
               "rotated fetch results return to original account order before ranking")
        expect(max(first.maximum, second.maximum) <= limit,
               "fair retry rotation preserves the five-request concurrency limit")
    }

    private static func stickyAtTailStartsFirstAndRestoresAccountOrder() {
        let order = PreloadProviderRotation.order(
            count: 50,
            attemptSequence: 1,
            stride: NextEpisodePreloadPolicy.providerRotationStride,
            prioritizedIndex: 49
        )
        expect(order.first == 49,
               "a remembered provider at the account tail enters the first request window")
        expect(Set(order) == Set(0..<50) && order.count == 50,
               "sticky prioritization keeps every provider exactly once")
        let rotated = order.map { Optional("addon-\($0)") }
        let restored = PreloadProviderRotation.restoreOriginalOrder(
            rotated,
            order: order,
            count: 50
        )
        expect(restored.compactMap { $0 } == (0..<50).map { "addon-\($0)" },
               "sticky-first fetching restores account order before ranking")
    }

    private static func productionAttemptWiringRotatesEveryRetry() {
        let expectedLeadingProviders = [0, 20, 40, 10]
        let stickyIndex = 49
        let observed = (1...4).map { sequence -> Int? in
            let request = NextEpisodePreparationRequest(
                episodeID: "tt-test:1:2",
                attemptSequence: sequence,
                deadline: 100,
                nearCredits: sequence == 4,
                protectedTorrentHash: nil
            )
            let order = PreloadProviderRotation.order(
                count: 50,
                request: request,
                stride: NextEpisodePreloadPolicy.providerRotationStride,
                prioritizedIndex: stickyIndex
            )
            expect(order.first == stickyIndex,
                   "attempt \(sequence) keeps the sticky provider in the first window")
            return order.dropFirst().first
        }
        expect(
            observed.compactMap { $0 } == expectedLeadingProviders,
            "player attempts 1, 2, 3 and 4 reach the exact production rotation windows"
        )

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let player = try? String(
            contentsOf: root.appendingPathComponent("app/Sources/PlayerScreen.swift"),
            encoding: .utf8
        )
        let detail = try? String(
            contentsOf: root.appendingPathComponent("app/SourcesiOS/iOSDetailView.swift"),
            encoding: .utf8
        )
        expect(
            player?.contains("let request = attempt.preparationRequest") == true
                && player?.contains("result = await SeriesSourceSticky.$resolvingChoice.withValue(choice)") == true
                && player?.contains("await warm(request)") == true
                && player?.contains("rewarmOutcome = await SeriesSourceSticky.$resolvingChoice.withValue(choice)") == true
                && player?.contains("await rewarm(retained, request)") == true,
            "PlayerScreen warms or re-warms the admitted request under its captured source/language choice"
        )
        expect(
            detail?.contains("EpisodeSourceCollection.rawGroups(sources: sources, episodeID: request.episodeID") == true
                && detail?.contains("attemptSequence: request.attemptSequence") == true,
            "iOS/macOS production warming rotates providers from the player request sequence"
        )
    }

    private static func cancellationStopsSchedulingNewAddons() async {
        let counter = ConcurrencyCounter()
        let task = Task {
            await BoundedPreloadWorkPool.map(
                Array(0..<50),
                limit: 5,
                timeoutNanoseconds: 5_000_000_000
            ) { value in
                await counter.begin(value)
                try? await Task<Never, Never>.sleep(nanoseconds: 1_000_000_000)
                await counter.end()
                return value
            }
        }
        try? await Task<Never, Never>.sleep(nanoseconds: 20_000_000)
        task.cancel()
        _ = await task.value
        let snapshot = await counter.snapshot()
        expect(snapshot.started.count <= 5,
               "canceling an attempt prevents the sliding window from launching more add-ons")
    }

    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        func mark() {
            lock.withLock { value = true }
        }

        func snapshot() -> Bool {
            lock.withLock { value }
        }
    }

    private static func absoluteDeadlineCancelsTheWrappedOperation() async {
        let flag = CancellationFlag()
        let startedAt = ProcessInfo.processInfo.systemUptime
        let value: Int? = await BoundedPreloadWorkPool.valueBeforeDeadline(
            startedAt + 0.03
        ) {
            await withTaskCancellationHandler {
                do {
                    try await Task<Never, Never>.sleep(nanoseconds: 5_000_000_000)
                    return 7
                } catch {
                    return -1
                }
            } onCancel: {
                flag.mark()
            }
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        expect(value == nil,
               "the absolute preparation deadline returns no late phase value")
        expect(flag.snapshot(),
               "the absolute preparation deadline cancels the wrapped operation")
        expect(elapsed < 0.5,
               "a cooperative wrapped operation cannot hold the owner past its deadline")
    }
}

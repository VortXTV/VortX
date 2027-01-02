import Foundation

@main
private enum DiagnosticPlaybackIntegrityPolicyTests {
    private struct Token: Equatable {
        let value: Int
    }

    nonisolated(unsafe) private static var passed = 0

    static func main() {
        testExactPreviewFixture()
        testBoundariesAndCounterexamples()
        testMissingEvidenceAndRuntimeVetoes()
        testAttemptOwnershipAndOneShotVerdict()
        testLatePendingEvidenceAndAppleWiring()
        testEpisodeResolutionDeadlineOwnership()
        testTrickplayIdentityGates()
        testEOFFailOpenRequiresFirstFrameOwnership()
        testMismatchRecovery()
        testDeferredResumeDelivery()
        testDeferredResumePersistenceFloor()
        testRetryResumeDeliveryAfterInitialLatch()
        testDeferredResumeGenerationOwnership()
        testMismatchRecoveryDeliversOriginalResume()
        testAcceptedDurationSideEffectOwnership()
        testIssuedPendingEpisodeReentryOwnership()
        testAutomaticPickQualityFloor()
        testQualityFloorHopWiring()
        print("DiagnosticPlaybackIntegrityPolicyTests: \(passed)/\(passed) passed")
    }

    private static func expect(
        _ condition: @autoclosure () -> Bool,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard condition() else {
            fatalError("\(file):\(line): \(message)")
        }
        passed += 1
    }

    private static func evidence(
        isLibMPV: Bool = true,
        season: Int? = 2,
        episode: Int? = 1,
        isLive: Bool = false,
        isTrailer: Bool = false,
        claimedResolutionRank: Int = 1080,
        actualWidth: Int = 1280,
        actualHeight: Int = 720,
        framesPerSecond: Double = 1,
        durationSeconds: Double = 120,
        trackListObserved: Bool = true,
        audioTrackCount: Int = 0,
        expectedRuntimeSeconds: Double? = nil
    ) -> EpisodicAssetSanityPolicy.Evidence {
        .init(
            isLibMPV: isLibMPV,
            season: season,
            episode: episode,
            isLive: isLive,
            isTrailer: isTrailer,
            claimedResolutionRank: claimedResolutionRank,
            actualWidth: actualWidth,
            actualHeight: actualHeight,
            framesPerSecond: framesPerSecond,
            durationSeconds: durationSeconds,
            trackListObserved: trackListObserved,
            audioTrackCount: audioTrackCount,
            expectedRuntimeSeconds: expectedRuntimeSeconds
        )
    }

    private static func testExactPreviewFixture() {
        expect(
            EpisodicAssetSanityPolicy.verdict(for: evidence()) == .reject,
            "the diagnostic 13 1080p-labelled, 720p, 1fps, 120s, audio-less episode asset is rejected"
        )
        expect(
            EpisodicAssetSanityPolicy.verdict(
                for: evidence(actualWidth: 720, actualHeight: 1280)
            ) == .reject,
            "dimension comparison is orientation-safe"
        )
    }

    private static func testBoundariesAndCounterexamples() {
        expect(
            EpisodicAssetSanityPolicy.verdict(
                for: evidence(framesPerSecond: 1.5, durationSeconds: 180)
            ) == .reject,
            "the strict fps and duration boundaries reject"
        )
        expect(
            EpisodicAssetSanityPolicy.verdict(
                for: evidence(actualWidth: 1281)
            ) == .accept,
            "a dimension above the preview ceiling is not rejected"
        )
        expect(
            EpisodicAssetSanityPolicy.verdict(
                for: evidence(framesPerSecond: 1.501)
            ) == .accept,
            "motion above the strict ceiling is not rejected"
        )
        expect(
            EpisodicAssetSanityPolicy.verdict(
                for: evidence(durationSeconds: 180.001)
            ) == .accept,
            "longer media is not rejected"
        )
        expect(
            EpisodicAssetSanityPolicy.verdict(
                for: evidence(audioTrackCount: 1)
            ) == .accept,
            "an audio-bearing asset is not rejected"
        )
        expect(
            EpisodicAssetSanityPolicy.verdict(
                for: evidence(isLibMPV: false)
            ) == .accept,
            "AVPlayer is outside this libmpv-only guard"
        )
        expect(
            EpisodicAssetSanityPolicy.verdict(
                for: evidence(season: nil)
            ) == .accept,
            "movies and unnumbered media are outside the guard"
        )
        expect(
            EpisodicAssetSanityPolicy.verdict(
                for: evidence(isLive: true)
            ) == .accept,
            "live media is outside the guard"
        )
        expect(
            EpisodicAssetSanityPolicy.verdict(
                for: evidence(isTrailer: true)
            ) == .accept,
            "trailers are outside the guard"
        )
        expect(
            EpisodicAssetSanityPolicy.verdict(
                for: evidence(claimedResolutionRank: 720)
            ) == .accept,
            "a source that only claimed 720p is not a quality mismatch"
        )
    }

    private static func testMissingEvidenceAndRuntimeVetoes() {
        expect(
            EpisodicAssetSanityPolicy.verdict(
                for: evidence(actualWidth: 0)
            ) == .wait,
            "missing dimensions wait"
        )
        expect(
            EpisodicAssetSanityPolicy.verdict(
                for: evidence(framesPerSecond: 0)
            ) == .wait,
            "missing fps waits"
        )
        expect(
            EpisodicAssetSanityPolicy.verdict(
                for: evidence(durationSeconds: 0)
            ) == .wait,
            "missing duration waits"
        )
        expect(
            EpisodicAssetSanityPolicy.verdict(
                for: evidence(trackListObserved: false)
            ) == .wait,
            "an empty but unobserved track list cannot prove zero audio"
        )
        expect(
            EpisodicAssetSanityPolicy.verdict(
                for: evidence(expectedRuntimeSeconds: 599)
            ) == .accept,
            "a genuinely short expected episode vetoes rejection"
        )
        expect(
            EpisodicAssetSanityPolicy.verdict(
                for: evidence(durationSeconds: 151, expectedRuntimeSeconds: 600)
            ) == .accept,
            "an actual duration above 25 percent of expected vetoes rejection"
        )
        expect(
            EpisodicAssetSanityPolicy.verdict(
                for: evidence(durationSeconds: 150, expectedRuntimeSeconds: 600)
            ) == .reject,
            "the exact 25 percent boundary remains eligible"
        )
    }

    private static func testLatePendingEvidenceAndAppleWiring() {
        let incoming = Token(value: 91)
        var preview = EpisodicAssetSanityAttempt<Token>()
        preview.begin(owner: incoming)
        expect(preview.evaluate(owner: incoming, evidence: evidence(trackListObserved: false)) == .waiting,
               "a rendered pending file does not certify an unobserved track inventory")
        expect(preview.evaluate(owner: incoming, evidence: evidence(durationSeconds: 30)) == .rejected,
               "late duration and track evidence reject the pending placeholder before acceptance")
        expect(preview.acceptIncompleteEvidence(owner: incoming) == .settled(.reject),
               "grace cannot undo the late placeholder rejection")
        var healthy = EpisodicAssetSanityAttempt<Token>()
        healthy.begin(owner: incoming)
        expect(healthy.evaluate(owner: incoming, evidence: evidence(trackListObserved: false)) == .waiting,
               "healthy pending media initially waits for its own evidence")
        expect(healthy.evaluate(owner: incoming, evidence: evidence(durationSeconds: 1398, audioTrackCount: 1)) == .accepted,
               "late complete healthy evidence accepts without waiting for the five-second grace")
        expect(healthy.evaluate(owner: incoming, evidence: evidence()) == .settled(.accept),
               "the accepted pending verdict is one-shot")
        expect(EpisodicAssetSanityPolicy.verdict(for: evidence(actualWidth: 3840, actualHeight: 2160,
               framesPerSecond: 24, durationSeconds: 30, audioTrackCount: 1, expectedRuntimeSeconds: 1398)) == .reject,
               "known long-runtime mismatch still rejects even with high resolution, motion and audio")
        expect(EpisodicAssetSanityPolicy.verdict(for: evidence(actualWidth: 3840, actualHeight: 2160,
               framesPerSecond: 24, durationSeconds: 1398, audioTrackCount: 1, expectedRuntimeSeconds: 1398)) == .accept,
               "healthy full-runtime content remains accepted")

        // This is a source-wiring contract, not a claim to instantiate SwiftUI in the pure-policy harness.
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        for path in ["app/Sources/PlayerScreen.swift", "app/SourcesTV/TVPlayerView.swift"] {
            let source = try! String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            expect(source.contains("pendingAdvance?.deferredDuration = value\n                recheckParkedAssetAfterTelemetry(loadToken: loadToken)")
                   && source.contains("pendingAdvance?.deferredTrackList = true\n                recheckParkedAssetAfterTelemetry(loadToken: loadToken)"),
                   "\(path): pending telemetry re-enters validation before the early deferral return")
            expect(source.contains("let observedMetadata = pending?.meta ?? metadata ?? curMeta")
                   && source.contains("season: observedMetadata?.season")
                   && source.contains("episode: observedMetadata?.episode")
                   && source.contains("pending?.deferredTrackList ?? (assetSanityTrackListToken == loadToken)"),
                   "\(path): pending evidence uses incoming identity and its own observation")
            expect(source.contains("assetSanityDeferredStartToken == loadToken,\n              !hasStartedPlaying")
                   && source.contains("handleProperty(MPVProperty.timePos,\n                       PlayerTimePositionEvent(seconds: assetSanityDeferredStartPosition"),
                   "\(path): only an owned already-rendered pending file may re-enter first-frame commit")
            expect(source.contains("if publishStartEffects, pendingAdvance == nil"),
                   "\(path): normal late acceptance cannot publish start effects for the outgoing identity")
            let deferred = source.components(separatedBy: "private func acceptIncompleteAssetSanityIfCurrent").last!
                .components(separatedBy: "private func settleAssetSanityIfPossible").first!
            expect(deferred.range(of: "assetSanityAttempt.evaluate")!.lowerBound
                   < deferred.range(of: "assetSanityAttempt.acceptIncompleteEvidence")!.lowerBound,
                   "\(path): the grace reevaluates late evidence before falling back")
            let firstFrame = source.components(separatedBy: "let validatingPendingAdvance = pendingAdvanceMetadata != nil").last!
            expect(firstFrame.range(of: "settleAssetSanityIfPossible")!.lowerBound
                   < firstFrame.range(of: "commitPendingAdvanceOnFirstFrame")!.lowerBound,
                   "\(path): full first-frame transaction validates before committing pending identity")
        }
    }

    private static func testAttemptOwnershipAndOneShotVerdict() {
        let first = Token(value: 1)
        let second = Token(value: 2)
        var attempt = EpisodicAssetSanityAttempt<Token>()
        attempt.begin(owner: first)
        expect(
            attempt.evaluate(owner: second, evidence: evidence()) == .stale,
            "a stale callback cannot settle another load"
        )
        expect(
            attempt.evaluate(
                owner: first,
                evidence: evidence(trackListObserved: false)
            ) == .waiting,
            "missing evidence leaves the current attempt open"
        )
        expect(
            attempt.evaluate(owner: first, evidence: evidence()) == .rejected,
            "later complete evidence settles the current attempt"
        )
        expect(
            attempt.evaluate(
                owner: first,
                evidence: evidence(audioTrackCount: 1)
            ) == .settled(.reject),
            "a terminal verdict is one-shot and cannot reverse"
        )
        attempt.begin(owner: second)
        expect(
            attempt.evaluate(
                owner: second,
                evidence: evidence(audioTrackCount: 1)
            ) == .accepted,
            "a new logical load resets the verdict"
        )
        expect(
            attempt.evaluate(owner: first, evidence: evidence()) == .stale,
            "the reset makes every old callback inert"
        )

        var incomplete = EpisodicAssetSanityAttempt<Token>()
        incomplete.begin(owner: first)
        expect(
            incomplete.evaluate(
                owner: first,
                evidence: evidence(trackListObserved: false)
            ) == .waiting,
            "incomplete evidence waits during the bounded observation window"
        )
        expect(
            incomplete.acceptIncompleteEvidence(owner: second) == .stale,
            "a stale observation deadline cannot accept another load"
        )
        expect(
            incomplete.acceptIncompleteEvidence(owner: first) == .accepted,
            "the exact load fails open after its bounded observation window"
        )
        expect(
            incomplete.evaluate(owner: first, evidence: evidence()) == .settled(.accept),
            "late preview-shaped evidence cannot reverse a fail-open terminal verdict"
        )
    }

    private static func testEpisodeResolutionDeadlineOwnership() {
        let owner = EpisodeResolutionOwner(
            episodeGeneration: 3,
            sourceGeneration: 7,
            videoID: "tt:2:1"
        )
        expect(
            EpisodeResolutionDeadlinePolicy.decision(
                captured: owner,
                current: owner,
                pendingVideoID: owner.videoID,
                admitted: false,
                exited: false
            ) == .timeOut,
            "the exact still-unadmitted owner times out"
        )
        expect(
            EpisodeResolutionDeadlinePolicy.decision(
                captured: owner,
                current: owner,
                pendingVideoID: owner.videoID,
                admitted: true,
                exited: false
            ) == .ignore,
            "admission atomically retires the deadline"
        )
        expect(
            EpisodeResolutionDeadlinePolicy.decision(
                captured: owner,
                current: .init(
                    episodeGeneration: 4,
                    sourceGeneration: 7,
                    videoID: owner.videoID
                ),
                pendingVideoID: owner.videoID,
                admitted: false,
                exited: false
            ) == .ignore,
            "a superseded episode generation cannot be failed by the old deadline"
        )
        expect(
            EpisodeResolutionDeadlinePolicy.decision(
                captured: owner,
                current: .init(
                    episodeGeneration: 3,
                    sourceGeneration: 8,
                    videoID: owner.videoID
                ),
                pendingVideoID: owner.videoID,
                admitted: false,
                exited: false
            ) == .ignore,
            "a superseded source generation cannot be failed by the old deadline"
        )
        let rearmedOwner = EpisodeResolutionOwner(
            episodeGeneration: owner.episodeGeneration,
            sourceGeneration: owner.sourceGeneration + 1,
            videoID: owner.videoID
        )
        expect(
            EpisodeResolutionDeadlinePolicy.decision(
                captured: rearmedOwner,
                current: rearmedOwner,
                pendingVideoID: rearmedOwner.videoID,
                admitted: false,
                exited: false
            ) == .timeOut,
            "a replacement source can re-arm the same episode under its newly claimed generation"
        )
        expect(
            EpisodeResolutionDeadlinePolicy.decision(
                captured: owner,
                current: nil,
                pendingVideoID: owner.videoID,
                admitted: false,
                exited: false
            ) == .ignore,
            "an invalidated resolution owner makes the old deadline inert"
        )
        expect(
            EpisodeResolutionDeadlinePolicy.decision(
                captured: owner,
                current: owner,
                pendingVideoID: "tt:2:2",
                admitted: false,
                exited: false
            ) == .ignore,
            "a different pending video is not owned by the old deadline"
        )
        expect(
            EpisodeResolutionDeadlinePolicy.decision(
                captured: owner,
                current: owner,
                pendingVideoID: owner.videoID,
                admitted: false,
                exited: true
            ) == .ignore,
            "exit makes the old deadline inert"
        )
    }

    private static func testTrickplayIdentityGates() {
        expect(
            !EpisodeTrickplayIdentityPolicy.shouldRekey(
                committedPendingAdvance: false
            ),
            "a physical source switch does not re-key episode trickplay"
        )
        expect(
            EpisodeTrickplayIdentityPolicy.shouldRekey(
                committedPendingAdvance: true
            ),
            "the incoming first-frame identity commit re-keys exactly once"
        )
        var generation = TrickplayIdentityGeneration()
        let outgoing = generation.advance()
        let incoming = generation.advance()
        expect(
            !generation.accepts(outgoing),
            "a slow outgoing TMDB identity result cannot publish after re-key"
        )
        expect(
            generation.accepts(incoming),
            "the current identity result remains admissible"
        )
    }

    private static func testEOFFailOpenRequiresFirstFrameOwnership() {
        let current = Token(value: 1)
        let stale = Token(value: 2)
        expect(
            !EpisodicAssetSanityPolicy.canAcceptIncompleteEvidenceAtEOF(
                callbackOwner: current,
                deferredFirstFrameOwner: nil,
                hasStartedPlaying: false
            ),
            "a zero-frame EOF cannot fail open"
        )
        expect(
            !EpisodicAssetSanityPolicy.canAcceptIncompleteEvidenceAtEOF(
                callbackOwner: current,
                deferredFirstFrameOwner: stale,
                hasStartedPlaying: true
            ),
            "a stale first-frame owner cannot authorize EOF fail-open"
        )
        expect(
            !EpisodicAssetSanityPolicy.canAcceptIncompleteEvidenceAtEOF(
                callbackOwner: current,
                deferredFirstFrameOwner: current,
                hasStartedPlaying: false
            ),
            "the exact token still requires an observed first frame"
        )
        expect(
            EpisodicAssetSanityPolicy.canAcceptIncompleteEvidenceAtEOF(
                callbackOwner: current,
                deferredFirstFrameOwner: current,
                hasStartedPlaying: true
            ),
            "the exact started load may fail open at EOF"
        )
    }

    private static func testMismatchRecovery() {
        expect(
            EpisodicAssetSanityPolicy.recovery(
                explicitPick: false,
                continueWatching: false,
                hasAlternative: true,
                originalResumeSeconds: 5_400
            ) == .hop(originalResumeSeconds: 5_400),
            "automatic mismatch preserves the original requested resume"
        )
        expect(
            EpisodicAssetSanityPolicy.recovery(
                explicitPick: true,
                continueWatching: true,
                hasAlternative: true,
                originalResumeSeconds: 5_400
            ) == .hop(originalResumeSeconds: 5_400),
            "Continue Watching may recover even though its exact first source is honored"
        )
        expect(
            EpisodicAssetSanityPolicy.recovery(
                explicitPick: true,
                continueWatching: false,
                hasAlternative: true,
                originalResumeSeconds: 5_400
            ) == .showMismatch,
            "an explicit source pick surfaces the mismatch"
        )
        expect(
            EpisodicAssetSanityPolicy.recovery(
                explicitPick: false,
                continueWatching: false,
                hasAlternative: false,
                originalResumeSeconds: 5_400
            ) == .showMismatch,
            "an automatic mismatch with no alternative surfaces the mismatch"
        )
    }

    private static func testDeferredResumeDelivery() {
        expect(
            DeferredResumePolicy.decision(
                targetSeconds: 5_400,
                observedDurationSeconds: 0,
                engineDurationSeconds: 0,
                deadlineReached: false
            ) == .wait,
            "an unknown duration keeps the resume pending"
        )
        expect(
            DeferredResumePolicy.decision(
                targetSeconds: 5_400,
                observedDurationSeconds: 0,
                engineDurationSeconds: 7_200,
                deadlineReached: false
            ) == .seek(to: 5_400),
            "the engine duration can release a resume when the surface duration is still unknown"
        )
        expect(
            DeferredResumePolicy.decision(
                targetSeconds: 5_400,
                observedDurationSeconds: 5_405,
                engineDurationSeconds: 7_200,
                deadlineReached: false
            ) == .clear,
            "a known near-end target clears without seeking"
        )
        expect(
            DeferredResumePolicy.decision(
                targetSeconds: 5_400,
                observedDurationSeconds: 0,
                engineDurationSeconds: 0,
                deadlineReached: true
            ) == .clear,
            "the bounded deadline clears an unresolved resume"
        )
    }

    private static func testDeferredResumePersistenceFloor() {
        var floor = DeferredResumeFloorPolicy.armedFloor(targetSeconds: 5_400)
        expect(
            floor == 5_400,
            "arming a delayed resume immediately installs its persistence floor"
        )
        floor = DeferredResumeFloorPolicy.floorAfterDecision(
            currentFloor: floor,
            targetSeconds: 5_400,
            decision: .wait
        )
        expect(
            floor == 5_400
                && !DeferredResumeFloorPolicy.allowsPersistence(
                    positionSeconds: 1, currentFloor: floor
                ),
            "a low first frame cannot persist while delayed resume waits for duration"
        )
        floor = DeferredResumeFloorPolicy.floorAfterDecision(
            currentFloor: floor,
            targetSeconds: 5_400,
            decision: .seek(to: 5_400)
        )
        expect(
            floor == 5_400,
            "issuing the seek retains the floor until playback confirms it landed"
        )
        floor = DeferredResumeFloorPolicy.floorAfterAcceptedPlayback(
            currentFloor: floor,
            positionSeconds: 5_399
        )
        expect(
            floor == 5_400,
            "a pre-target playback tick cannot release the persistence floor"
        )
        floor = DeferredResumeFloorPolicy.floorAfterAcceptedPlayback(
            currentFloor: floor,
            positionSeconds: 5_400
        )
        expect(
            floor == nil
                && DeferredResumeFloorPolicy.allowsPersistence(
                    positionSeconds: 5_400, currentFloor: floor
                ),
            "the exact accepted post-seek tick releases persistence"
        )
        let abandoned = DeferredResumeFloorPolicy.floorAfterDecision(
            currentFloor: 5_400,
            targetSeconds: 5_400,
            decision: .clear
        )
        expect(
            abandoned == nil,
            "an explicit invalid-target or deadline clear retires its own floor"
        )
        expect(
            DeferredResumeFloorPolicy.floorAfterDecision(
                currentFloor: 7_200,
                targetSeconds: 5_400,
                decision: .clear
            ) == 7_200,
            "a stale clear cannot retire another resume floor"
        )
    }

    private static func testRetryResumeDeliveryAfterInitialLatch() {
        let appliedInitialResume = true
        let owner = Token(value: 1)
        let newerOwner = Token(value: 2)
        expect(
            RetryResumeTargetPolicy.ownedRequestedResume(
                activeOwner: Optional<Token>.none,
                attemptOwner: Optional<Token>.none,
                terminalRetiredOwner: Optional<Token>.none,
                requestedResumeSeconds: 5_400
            ) == nil,
            "nil owner equality cannot revive stale retry state"
        )
        expect(
            RetryResumeTargetPolicy.ownedRequestedResume(
                activeOwner: owner,
                attemptOwner: owner,
                terminalRetiredOwner: nil,
                requestedResumeSeconds: 5_400
            ) == 5_400,
            "the exact active attempt owns its requested retry origin"
        )
        expect(
            RetryResumeTargetPolicy.ownedRequestedResume(
                activeOwner: Optional<Token>.none,
                attemptOwner: owner,
                terminalRetiredOwner: owner,
                requestedResumeSeconds: 5_400
            ) == 5_400,
            "manual Retry preserves the exact source-hop origin after native terminal retirement"
        )
        expect(
            RetryResumeTargetPolicy.ownedRequestedResume(
                activeOwner: newerOwner,
                attemptOwner: owner,
                terminalRetiredOwner: owner,
                requestedResumeSeconds: 5_400
            ) == nil,
            "a newer active command rejects a previously retired attempt owner"
        )
        let retryTarget = RetryResumeTargetPolicy.target(
            isLive: false,
            hasStartedPlaying: false,
            currentTimeSeconds: 0,
            activeRequestedResumeSeconds: 5_400,
            fallbackResumeSeconds: 120,
            persistenceFloorSeconds: nil
        )
        expect(
            appliedInitialResume && retryTarget == 5_400,
            "a consumed initial-resume latch cannot replace the active load's retry origin"
        )

        var attempt = DeferredResumeAttempt()
        let ticket = attempt.begin(targetSeconds: retryTarget)
        var floor = DeferredResumeFloorPolicy.armedFloor(
            targetSeconds: ticket.targetSeconds
        )
        let unknownDuration = DeferredResumePolicy.decision(
            targetSeconds: ticket.targetSeconds,
            observedDurationSeconds: 0,
            engineDurationSeconds: 0,
            deadlineReached: false
        )
        floor = DeferredResumeFloorPolicy.floorAfterDecision(
            currentFloor: floor,
            targetSeconds: ticket.targetSeconds,
            decision: unknownDuration
        )
        expect(
            unknownDuration == .wait
                && !DeferredResumeFloorPolicy.allowsPersistence(
                    positionSeconds: 2, currentFloor: floor
                ),
            "an initially durationless retry blocks low progress persistence"
        )

        let laterDuration = DeferredResumePolicy.decision(
            targetSeconds: ticket.targetSeconds,
            observedDurationSeconds: 0,
            engineDurationSeconds: 7_200,
            deadlineReached: false
        )
        floor = DeferredResumeFloorPolicy.floorAfterDecision(
            currentFloor: floor,
            targetSeconds: ticket.targetSeconds,
            decision: laterDuration
        )
        expect(
            laterDuration == .seek(to: 5_400)
                && floor == 5_400
                && attempt.complete(ticket),
            "a later engine duration delivers the exact retry resume once and retains its floor"
        )
        expect(
            !attempt.complete(ticket),
            "the accepted retry cannot deliver its deferred seek twice"
        )

        expect(
            RetryResumeTargetPolicy.target(
                isLive: false,
                hasStartedPlaying: false,
                currentTimeSeconds: 0,
                activeRequestedResumeSeconds: 3_600,
                fallbackResumeSeconds: 900,
                persistenceFloorSeconds: 5_400
            ) == 5_400,
            "an existing forward-only persistence floor remains the highest retry authority"
        )
        expect(
            RetryResumeTargetPolicy.target(
                isLive: false,
                hasStartedPlaying: true,
                currentTimeSeconds: 2_400,
                activeRequestedResumeSeconds: 5_400,
                fallbackResumeSeconds: 900,
                persistenceFloorSeconds: nil
            ) == 2_400,
            "a started playback retry resumes from its live clock instead of a stale requested origin"
        )
        expect(
            RetryResumeTargetPolicy.target(
                isLive: true,
                hasStartedPlaying: false,
                currentTimeSeconds: 0,
                activeRequestedResumeSeconds: 5_400,
                fallbackResumeSeconds: 900,
                persistenceFloorSeconds: 5_400
            ) == 0,
            "a live retry never inherits a stale VOD origin or persistence floor"
        )
    }

    private static func testDeferredResumeGenerationOwnership() {
        var attempt = DeferredResumeAttempt()
        let first = attempt.begin(targetSeconds: 5_400)
        let replacement = attempt.begin(targetSeconds: 5_400)
        expect(
            !attempt.owns(first) && attempt.owns(replacement),
            "a newer same-target generation retires the stale resume task"
        )
        expect(
            !attempt.complete(first),
            "a stale generation cannot complete the replacement resume"
        )
        expect(
            attempt.complete(replacement),
            "the current generation completes once"
        )
        expect(
            !attempt.complete(replacement),
            "a completed resume cannot seek twice"
        )
    }

    private static func testMismatchRecoveryDeliversOriginalResume() {
        guard case .hop(let originalResume) = EpisodicAssetSanityPolicy.recovery(
            explicitPick: false,
            continueWatching: true,
            hasAlternative: true,
            originalResumeSeconds: 5_400
        ) else {
            fatalError("automatic mismatch must hop")
        }
        var attempt = DeferredResumeAttempt()
        let ticket = attempt.begin(targetSeconds: originalResume)
        expect(
            DeferredResumePolicy.decision(
                targetSeconds: ticket.targetSeconds,
                observedDurationSeconds: 0,
                engineDurationSeconds: 0,
                deadlineReached: false
            ) == .wait,
            "mismatch recovery retains the original resume through slow source startup"
        )
        expect(
            DeferredResumePolicy.decision(
                targetSeconds: ticket.targetSeconds,
                observedDurationSeconds: 7_200,
                engineDurationSeconds: 0,
                deadlineReached: false
            ) == .seek(to: 5_400),
            "mismatch recovery delivers the original 5400-second resume once duration arrives"
        )
        expect(
            attempt.complete(ticket),
            "the delivered mismatch resume completes its exact generation"
        )
    }

    private static func testAcceptedDurationSideEffectOwnership() {
        let current = Token(value: 1)
        let stale = Token(value: 2)
        expect(
            !EpisodicAssetSanityPolicy.canPublishDurationSideEffects(
                callbackOwner: current,
                acceptedOwner: nil,
                durationSeconds: 120
            ),
            "preview duration side effects wait until asset sanity accepts the load"
        )
        expect(
            !EpisodicAssetSanityPolicy.canPublishDurationSideEffects(
                callbackOwner: stale,
                acceptedOwner: current,
                durationSeconds: 3_600
            ),
            "a stale load cannot publish duration-keyed community state"
        )
        expect(
            EpisodicAssetSanityPolicy.canPublishDurationSideEffects(
                callbackOwner: current,
                acceptedOwner: current,
                durationSeconds: 3_600
            ),
            "the exact accepted load may publish duration-keyed community state"
        )
        expect(
            !EpisodicAssetSanityPolicy.canPublishDurationSideEffects(
                callbackOwner: current,
                acceptedOwner: current,
                durationSeconds: 0
            ),
            "a non-positive duration cannot publish duration-keyed community state"
        )
    }

    private static func testIssuedPendingEpisodeReentryOwnership() {
        expect(
            IssuedPendingEpisodeReentryPolicy.shouldPreserve(
                issued: true,
                terminal: false
            ),
            "an issued uncommitted episode is preserved before a newer resolve starts"
        )
        expect(
            !IssuedPendingEpisodeReentryPolicy.shouldPreserve(
                issued: false,
                terminal: false
            ),
            "an unissued pending episode has no active player command to preserve"
        )
        expect(
            !IssuedPendingEpisodeReentryPolicy.shouldPreserve(
                issued: true,
                terminal: true
            ),
            "a terminal pending episode is not restored"
        )
        let incoming = URL(string: "https://media.example/episode-2")!
        let outgoing = URL(string: "https://media.example/episode-1")!
        for (issued, token, pending, mounted, allowed) in [
            (true, true, incoming, incoming, true),
            (false, true, incoming, incoming, false),
            (true, false, incoming, incoming, false),
            (true, true, incoming, outgoing, false),
            (true, true, nil, nil, false)
        ] as [(Bool, Bool, URL?, URL?, Bool)] {
            expect(
                IssuedPendingEpisodeReentryPolicy.canRetryMountedFile(
                    issued: issued, hasToken: token, pendingURL: pending, mountedURL: mounted
                ) == allowed,
                "only a file actually issued for this episode can remain parked for an in-place retry"
            )
        }
    }

    /// An automatic binge pick whose decoded picture falls below the chosen
    /// resolution floor is rejected at its first frame. The incident file claimed 1080p and decoded 640x480.
    private static func testAutomaticPickQualityFloor() {
        typealias P = EpisodicAssetSanityPolicy
        let incident = evidence(claimedResolutionRank: 1080, actualWidth: 640, actualHeight: 480,
                                framesPerSecond: 23.976, durationSeconds: 1414, audioTrackCount: 2)
        var late = EpisodicAssetSanityAttempt<Int>()
        late.begin(owner: 8)
        let unknown = evidence(claimedResolutionRank: 0, actualWidth: 0, actualHeight: 0)
        expect(late.evaluate(owner: 8, evidence: unknown, awaitingPicture: true) == .waiting,
               "an unlabelled automatic pick with a floor waits for its decoded dimensions")
        expect(late.evaluate(owner: 7, evidence: incident, awaitingPicture: true) == .stale,
               "a previous load cannot settle the incoming frame")
        expect(late.evaluate(owner: 8, evidence: incident, awaitingPicture: true) == .accepted,
               "the first known size reaches the quality gate exactly once")
        late.begin(owner: 9)
        expect(late.evaluate(owner: 9, evidence: unknown, awaitingPicture: true) == .waiting
               && late.acceptIncompleteEvidence(owner: 9) == .accepted,
               "a genuinely unknown size still times out on the current load")
        expect(P.verdict(for: incident) == .accept, "fixture: the preview check alone accepts the incident file")
        expect(P.qualityVerdict(evidence: incident, floor: 1080, automatic: true) == .reject,
               "an automatic pick decoding 640x480 under a 1080 floor is rejected")
        expect(P.qualityVerdict(evidence: incident, floor: 1080, automatic: false) == .accept,
               "a manual pick is exempt")
        expect(P.qualityVerdict(evidence: incident, floor: nil, automatic: true) == .accept
               && P.qualityVerdict(evidence: incident, floor: 0, automatic: true) == .accept,
               "no floor, no check")
        for (width, height) in [(1440, 1080), (1920, 800), (1916, 796)] {
            expect(P.qualityVerdict(evidence: evidence(actualWidth: width, actualHeight: height), floor: 1080,
                                    automatic: true) == .accept,
                   "\(width)x\(height) passes a 1080 floor (scope, 4:3 and slight crops count by their full rung)")
        }
        // Decoded class = max(class by width, class by height). Width buckets: 3200 and wider is 2160, 1800 and
        // wider is 1080, 1200 and wider is 720. There is no 1440 width bucket, so an ultrawide 1080p frame
        // stays 1080 and only a real 1440-line picture reaches 1440.
        for (width, height, expected) in [
            (1920, 800, 1080), (1916, 796, 1080), (1440, 1080, 1080), (2560, 1080, 1080), (3440, 1080, 2160),
            (3840, 1600, 2160), (3840, 2160, 2160), (2560, 1440, 1440), (1920, 1080, 1080),
            (1280, 534, 720), (1276, 534, 720), (1280, 720, 720), (1024, 576, 576), (854, 480, 480), (640, 480, 480)
        ] {
            expect(P.decodedResolutionClass(width: width, height: height) == expected,
                   "decoded class of \(width)x\(height) is \(expected)")
        }
        for explicitPick in [false, true] {
            for resume in [false, true] {
                for inPlayerAdvance in [false, true] {
                    expect(P.gatesDecodedQuality(explicitPick: explicitPick, resume: resume,
                                                 inPlayerAdvance: inPlayerAdvance)
                           == (!explicitPick && !resume && inPlayerAdvance),
                           "only an automatic pick for an episode reached in the player meets the decoded floor")
                }
            }
        }
        expect(P.decodedFloor(width: 2560, height: 1080) == 1080,
               "an ultrawide 1080p episode records a 1080 floor, never 1440")
        let ultrawideFloor = P.decodedFloor(width: 2560, height: 1080)
        expect(P.qualityVerdict(evidence: evidence(actualWidth: 1920, actualHeight: 1080), floor: ultrawideFloor,
                                automatic: true) == .accept
               && P.qualityVerdict(evidence: evidence(actualWidth: 2560, actualHeight: 1080), floor: 1080,
                                   automatic: true) == .accept,
               "after an ultrawide 1080p episode, the same release's 1920x1080 and 2560x1080 files both pass")
        expect(P.qualityVerdict(evidence: evidence(actualWidth: 2560, actualHeight: 1080), floor: 1440,
                                automatic: true) == .reject,
               "an ultrawide 1080p frame does not reach a real 1440 floor")
        for (width, height) in [(1280, 720), (1276, 534), (720, 576), (854, 480), (640, 360)] {
            expect(P.qualityVerdict(evidence: evidence(actualWidth: width, actualHeight: height), floor: 1080,
                                    automatic: true) == .reject,
                   "\(width)x\(height) is below a 1080 floor")
        }
        expect(P.qualityVerdict(evidence: evidence(actualWidth: 1920, actualHeight: 1080), floor: 4000, automatic: true) == .reject
               && P.qualityVerdict(evidence: evidence(actualWidth: 3840, actualHeight: 1600), floor: 4000, automatic: true) == .accept,
               "a 4K floor requires 2160-line equivalent video")
        expect(P.qualityVerdict(evidence: evidence(actualWidth: 854, actualHeight: 480), floor: 720, automatic: true) == .reject,
               "a 720 floor rejects a 480 file")
        expect(P.decodedFloor(width: 1440, height: 1080) == 1080
            && P.decodedFloor(width: 1916, height: 796) == 1080
            && P.decodedFloor(width: 1276, height: 534) == 720
            && P.decodedFloor(width: 640, height: 480) == 480
            && P.decodedFloor(width: 0, height: 1080) == nil,
            "the outgoing frame sets a crop-tolerant floor only with known dimensions")
        expect(P.qualityVerdict(evidence: evidence(actualWidth: 3840, actualHeight: 1600), floor: 2160,
                               automatic: true, minimumHeight: 2160) == .reject
               && P.qualityVerdict(evidence: evidence(actualWidth: 3840, actualHeight: 1600), floor: 2160,
                                   automatic: true, minimumHeight: 1600) == .accept
               && P.qualityVerdict(evidence: evidence(actualWidth: 0, actualHeight: 0), floor: 2160,
                                   automatic: true, minimumHeight: 1600) == .reject
               && P.qualityVerdict(evidence: evidence(actualWidth: 1920, actualHeight: 720), floor: 2160,
                                   automatic: false, minimumHeight: 1600) == .accept,
               "the same width class cannot hide a drop from a displayed height of 2160")
        for (width, height, acceptable) in [(1920, 960, true), (1920, 800, true),
                                            (1280, 720, false), (0, 960, false), (1920, 0, false), (1920, 480, false)] {
            let result = P.qualityVerdict(evidence: evidence(actualWidth: width, actualHeight: height),
                                          floor: 1080, automatic: true, minimumHeight: 1080, sameRelease: true)
            expect(result == (acceptable ? .accept : .reject), "verified release permits a crop but never a downgrade")
        }
        expect(P.qualityVerdict(evidence: evidence(actualWidth: 1920, actualHeight: 960), floor: 1080,
                                automatic: true, minimumHeight: 1080) == .reject,
               "an unproven release still requires the original height")
        for (width, height, baseline) in [(3840, 1740, 1744), (3836, 1732, 1744), (1920, 800, 804)] {
            expect(P.qualityVerdict(evidence: evidence(actualWidth: width, actualHeight: height),
                                    floor: width >= 3200 ? 2160 : 1080, automatic: true,
                                    minimumHeight: baseline) == .accept,
                   "automatic same-tier episodes tolerate minor differences in crop or padding")
        }
        for (width, height, floor, baseline) in [(1920, 1079, 1080, 1080), (3840, 2159, 2160, 2160),
                                                 (1910, 1740, 2160, 1744), (3840, 1740, 0, 1744)] {
            expect(P.qualityVerdict(evidence: evidence(actualWidth: width, actualHeight: height),
                                    floor: floor, automatic: true, minimumHeight: baseline) == .reject,
                   "only an already cropped release with the same proven width tier gets a tolerance")
        }
        for (width, height) in [(0, 1740), (3840, 1600), (3840, 1727), (1920, 1080)] {
            expect(P.qualityVerdict(evidence: evidence(actualWidth: width, actualHeight: height),
                                    floor: 2160, automatic: true, minimumHeight: 1744) == .reject,
                   "crop allowance cannot excuse unknown dimensions, a large crop or a real downgrade")
        }
        expect(P.qualityVerdict(evidence: evidence(actualWidth: 0, actualHeight: 0), floor: 1080, automatic: true) == .accept,
               "unknown dimensions fail open")
        expect(P.qualityVerdict(evidence: evidence(isLive: true, actualWidth: 640, actualHeight: 480), floor: 1080, automatic: true) == .accept
               && P.qualityVerdict(evidence: evidence(isTrailer: true, actualWidth: 640, actualHeight: 480), floor: 1080, automatic: true) == .accept,
               "live and trailers are exempt")
        for (rung, step) in [(4000, 4), (2160, 4), (1440, 3), (1080, 3), (720, 2), (576, 1), (540, 1), (480, 1), (360, 0), (0, 0)] {
            expect(P.qualityStep(rung) == step, "the floor ladder: \(rung) is rung \(step)")
        }
        expect(P.recovery(explicitPick: false, continueWatching: false, hasAlternative: true,
                          originalResumeSeconds: 0) == .hop(originalResumeSeconds: 0),
               "the rejection reuses the existing recovery hop for an automatic pick with an alternative")
        expect(P.recovery(explicitPick: false, continueWatching: false, hasAlternative: false,
                          originalResumeSeconds: 0) == .showMismatch,
               "with no alternative the recovery requests a manual choice")
    }

    /// The quality floor runs at the one accepted-frame transition on both Apple players, hops at most once
    /// per advance or manual pick, and never commits a rejected episode.
    private static func testQualityFloorHopWiring() {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        for path in ["app/Sources/PlayerScreen.swift", "app/SourcesTV/TVPlayerView.swift"] {
            let source = try! String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            let gate = source.components(separatedBy: "private func hopIfBelowQualityFloor").last!
                .components(separatedBy: "\n    private func ").first!
            expect(source.contains("private func hopIfBelowQualityFloor"), "\(path): the quality floor gate exists")
            expect(gate.contains("EpisodicAssetSanityPolicy.qualityVerdict(")
                   && gate.contains("automatic: decodedQualityGateApplies"),
                   "\(path): only binge picks are checked; a manual pick, a resume and a fresh start are exempt")
            expect(source.contains("EpisodicAssetSanityPolicy.gatesDecodedQuality(\n            explicitPick: currentPickWasExplicit, resume: currentPlaybackIsResume,\n            inPlayerAdvance: currentEpisodeIsInPlayerAdvance\n        )"),
                   "\(path): the gate scope is the shared policy over the pick, the resume and the in-player advance")
            expect(source.contains("@State private var currentEpisodeIsInPlayerAdvance = false")
                   && source.components(separatedBy: "currentEpisodeIsInPlayerAdvance = false").count - 1 == 2
                   && source.contains("if closest != nil { recoveringWatchedRelease = false; currentEpisodeIsInPlayerAdvance = false }"),
                   "\(path): a player starts outside the binge, and once it advances in place only the last copy left ends it")
            let settleScope = source.components(separatedBy: "private func settleAssetSanityIfPossible").last!
                .components(separatedBy: "private func recheckParkedAssetAfterTelemetry").first!
            expect(settleScope.contains("awaitingPicture: decodedQualityGateApplies\n"),
                   "\(path): only a gated pick waits for the decoded picture before it commits")
            expect(gate.contains("let hasAlternative = !qualityFloorHopUsed && canReplaceRejectedAsset")
                   && gate.contains("qualityFloorHopUsed = true"),
                   "\(path): at most one quality hop per advance")
            expect(gate.contains("EpisodicAssetSanityPolicy.recovery(") && gate.contains("hasAlternative: hasAlternative")
                   && gate.contains("allowBeyondFailureBudget: true, rejectedFile: true")
                   && source.contains("let hasAlternative = canReplaceRejectedAsset")
                   && source.components(separatedBy: "allowBeyondFailureBudget: true, rejectedFile: true").count == 2
                   && gate.contains("hasDifferentFile(after: currentStream)")
                   && source.contains("allowBeyondFailureBudget: true\n            )")
                   && source.contains("let target = pending.selectionReceipt?.directNext")
                   && source.contains("maxHops: maxSourceHops, rejectedFile: rejectedFile)"),
                   "\(path): only a decoded quality failure excludes every mirror, a temporary preview can try another link")
            expect(gate.contains("assetSanityAttempt.invalidate()") && gate.contains("presentTerminalLoadFailure()")
                   && gate.contains("pendingAdvance?.terminal = true") && gate.contains("playbackDeadlineClock.isPaused"),
                   "\(path): refused or exhausted quality recovery cannot commit a known downgrade")
            expect(source.contains("let decoded = EpisodicAssetSanityPolicy.decodedFloor(")
                   && source.contains("decodedResolution: capped(decoded)"),
                   "\(path): the accepted decoder sets the next episode's baseline")
            expect(!gate.contains("VXProbeRedaction") || gate.contains("VXProbeRedaction.identityToken"),
                   "\(path): diagnostics carry no raw identity")
            let settle = source.components(separatedBy: "private func settleAssetSanityIfPossible").last!
                .components(separatedBy: "private func recheckParkedAssetAfterTelemetry").first!
            expect(settle.contains("if outcome == .accepted, hopIfBelowQualityFloor(loadToken: loadToken, metadata: metadata) {"),
                   "\(path): the gate runs once, at the accepted transition of the full first-frame validation")
            let grace = source.components(separatedBy: "private func acceptIncompleteAssetSanityIfCurrent").last!
                .components(separatedBy: "private func settleAssetSanityIfPossible").first!
            expect(grace.contains("if latest == .accepted || outcome == .accepted,\n               hopIfBelowQualityFloor(loadToken: loadToken, metadata: nil) {"),
                   "\(path): the bounded grace acceptance runs the same gate before committing")
            expect(grace.range(of: "hopIfBelowQualityFloor")!.lowerBound < grace.range(of: "if pendingAdvance != nil {")!.lowerBound,
                   "\(path): the gate runs before a parked advance can commit")
            expect(source.contains("qualityFloorHopUsed = false"), "\(path): an advance or a manual pick earns a fresh quality hop")
        }
        let player = try! String(contentsOf: root.appendingPathComponent("app/Sources/PlayerScreen.swift"), encoding: .utf8)
        let playerReset = player.components(separatedBy: "private func resetRuntimeForIssuedSourceSwitch").last!
            .components(separatedBy: "\n    private func ").first!
        expect(playerReset.contains("if userInitiated {\n            directSourceRefresh = .init(); watchedFile = nil\n            qualityFloorHopUsed = false"),
               "iOS/macOS: only an advance or a manual pick resets the quality hop, never the hop itself")
        let tv = try! String(contentsOf: root.appendingPathComponent("app/SourcesTV/TVPlayerView.swift"), encoding: .utf8)
        let tvSourceReset = tv.components(separatedBy: "private func resetRuntimeForIssuedSourceSwitch").last!
            .components(separatedBy: "\n    private func ").first!
        let tvEpisodeReset = tv.components(separatedBy: "private func resetRuntimeForIssuedEpisode").last!
            .components(separatedBy: "\n    private func ").first!
        expect(tvSourceReset.contains("if userInitiated {\n            directSourceRefresh = .init(); watchedFile = nil\n            qualityFloorHopUsed = false")
               && tvEpisodeReset.contains("qualityFloorHopUsed = false"),
               "tvOS: an advance or a manual pick resets the quality hop, never the hop itself")
        // LC-2: only an episode the player itself advanced to is a binge pick. Watch Now, Random Episode and
        // Up Next on Home start a fresh player; an audio restart or a retry of the same episode keeps its scope.
        let playerAdvance = player.components(separatedBy: "private func goToEpisode(").last!
            .components(separatedBy: "\n    private func ").first!
        expect(playerAdvance.contains("let advancesEpisode = videoId != curMeta?.videoId")
               && playerAdvance.contains("if issued, advancesEpisode { currentEpisodeIsInPlayerAdvance = true }"),
               "iOS/macOS: an issued in-place switch to another episode puts the player in the binge")
        let tvAdvance = tv.components(separatedBy: "private func play(episode v: CoreVideo").last!
            .components(separatedBy: "/// FIRST-FRAME COMMIT").first!
        expect(tvAdvance.contains("let advancesEpisode = v.id != m.videoId")
               && tvAdvance.components(separatedBy: "pendingAdvance?.issued = true\n").count - 1 == 2
               && tvAdvance.components(separatedBy: "if advancesEpisode { currentEpisodeIsInPlayerAdvance = true }").count - 1 == 2,
               "tvOS: both the prepared and the cold issue put the player in the binge")
    }
}

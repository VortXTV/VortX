// Focused executable harness for the position-driven automatic-skip policy.
//
//     swiftc -o /tmp/vortx-auto-skip-tests \
//         app/Sources/Player/SkipSegments.swift \
//         app/Tests/AutoSkipCountdownPolicyTests.swift \
//     && /tmp/vortx-auto-skip-tests

import Foundation

@MainActor private var failures = 0

@MainActor private func check(_ condition: Bool, _ name: String) {
    if condition {
        print("PASS  \(name)")
    } else {
        failures += 1
        print("FAIL  \(name)")
    }
}

private func intro(start: Double = 5, end: Double = 42) -> SkipSegment {
    SkipSegment(kind: .intro, start: start, end: end)
}

@main
@MainActor
enum AutoSkipCountdownPolicyTests {
    static func main() {
        skipCaptionsUseWholeFallbackPhrases()
        countdownUsesFiveActivePlaybackSeconds()
        pauseAndBufferingDoNotSpendTime()
        cancellationIsPerSegmentAndPermanentForTheMedia()
        seekOutsideInvalidatesPendingDecision()
        targetEndIsClampedToDuration()
        onlyFiredCreditsCanAdvanceAtEOF()
        onlyClosingCreditsMayBypassTheLastSeek()
        sourceRebindRetainsMediaMemoryButNewMediaResetsIt()
        staleButtonOwnershipCannotAffectAnIdenticalSegment()
        settingsMigrationPreservesExplicitOffAndDefaultsNewInstallsOn()
        kindChoicesOnlyLimitTheConfiguredDelay()
        introTimingIsPrivateAndBounded()

        print("")
        if failures == 0 {
            print("ALL PASS")
        } else {
            print("\(failures) FAILED")
            Foundation.exit(1)
        }
    }

    // The standalone executable has no app bundle. Its fallback must remain a usable phrase.
    private static func skipCaptionsUseWholeFallbackPhrases() {
        for (kind, name) in [(SkipSegment.Kind.intro, "Intro"), (.recap, "Recap"),
                             (.credits, "Credits"), (.preview, "Preview")] {
            let segment = SkipSegment(kind: kind, start: 1, end: 22)
            check(segment.label == "Skip \(name)" &&
                  segment.skipNowLabel == "Skip \(name.lowercased()) now" &&
                  segment.cancelLabel == "Cancel automatic skip for \(name.lowercased())",
                  "\(name) has a visible label and two distinct spoken actions")
            check(segment.countdownLabel(remaining: 0) == "Skip \(name) in 1s" &&
                  segment.countdownLabel(remaining: 1) == "Skip \(name) in 1s" &&
                  segment.countdownLabel(remaining: 2.1) == "Skip \(name) in 3s" &&
                  segment.countdownLabel(remaining: 120) == "Skip \(name) in 120s",
                  "\(name) countdown rounds up and never displays a zero-second prompt")
        }
    }

    private static func introTimingIsPrivateAndBounded() {
        let suite = "IntroPrompt.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let viewer = UUID(), other = UUID()
        let key = AutoSkipKinds.introKey(viewer) + ".promptOffsetSeconds"
        func choices(_ id: UUID?) -> AutoSkipKinds { .read(profile: id, in: defaults) }
        let baseline = choices(viewer)
        check(IntroPromptTiming.example(-10).contains("0:20") &&
              IntroPromptTiming.example(0).contains("appears at 0:30") &&
              IntroPromptTiming.example(10).contains("0:40") &&
              IntroPromptTiming.label(-1).hasPrefix("−1s") && IntroPromptTiming.label(1).hasPrefix("+1s"),
              "the live example follows signed seconds and reset")
        let zero = intro(start: 3, end: 20)
        let clipped = intro(start: 25, end: 25.5)
        let plan = SkipTimeline(segments: [zero, clipped], protectedUntil: 0)
        check(plan.manualPrompt(at: -0.01, offset: -10, pending: false) == nil &&
              plan.manualPrompt(at: 0, offset: -10, pending: false) == zero &&
              plan.manualPrompt(at: .nan, offset: -10, pending: false) == nil,
              "a lead never starts before playback or on invalid telemetry")
        check(plan.manualPrompt(at: 25, offset: 10, pending: false) == clipped &&
              plan.manualPrompt(at: 25.5, offset: 10, pending: false) == nil,
              "a subsecond intro clipped by a scene keeps its whole remaining span")
        for kind in [SkipSegment.Kind.recap, .credits, .preview] {
            let other = SkipSegment(kind: kind, start: 20, end: 40)
            let plan = SkipTimeline(segments: [other], protectedUntil: 0)
            check(plan.manualPrompt(at: 19, offset: -10, pending: false) == nil &&
                  plan.manualPrompt(at: 20, offset: 10, pending: false) == other &&
                  plan.manualPrompt(at: 40, offset: -10, pending: false) == nil,
                  "other cue boundaries stay unchanged for \(kind)")
        }
        defaults.set(-10, forKey: key)
        let early = choices(viewer)
        check(early != baseline && choices(other) == baseline && choices(nil) == baseline,
              "the prompt belongs only to the current profile on this device")
        defaults.set(Int.min, forKey: key)
        check(choices(viewer) == early, "stored lead saturates at ten seconds")
        defaults.set(10, forKey: key)
        let late = choices(viewer)
        defaults.set(Int.max, forKey: key)
        check(choices(viewer) == late && late != early && late != baseline,
              "stored delay saturates at ten seconds")
        check(early.delay(for: intro(), configured: 17) == 17 &&
              late.delay(for: intro(), configured: 17) == 17,
              "the original countdown duration remains independent of prompt preferences")
        defaults.set(0, forKey: key)
        check(choices(viewer) == baseline, "reset and an unset preference behave identically")
    }

    private static func kindChoicesOnlyLimitTheConfiguredDelay() {
        let suite = "AutoSkipKindsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let viewer = UUID(), other = UUID()
        let recap = SkipSegment(kind: .recap, start: 8, end: 27)
        AutoSkipSettings.setDelaySeconds(17, in: defaults)
        let configured = AutoSkipSettings.delaySeconds(in: defaults)
        check(AutoSkipKinds.read(profile: viewer, in: defaults).delay(for: intro(), configured: configured) == 17,
              "unset kinds inherit the exact custom delay")
        defaults.set(false, forKey: AutoSkipKinds.introKey(viewer))
        let chosen = AutoSkipKinds.read(profile: viewer, in: defaults)
        check(chosen.delay(for: intro(), configured: configured) == 0 &&
              chosen.delay(for: recap, configured: configured) == 17 &&
              chosen.delay(for: recap, configured: 0) == 0,
              "manual intros keep automatic recaps and cannot override Off")
        check(AutoSkipKinds.read(profile: other, in: defaults) == AutoSkipKinds() &&
              AutoSkipKinds.read(profile: nil, in: defaults) == AutoSkipKinds(),
              "another viewer or an unbound player inherits the existing setting")
        defaults.set(false, forKey: AutoSkipKinds.recapKey(viewer))
        let manual = AutoSkipKinds.read(profile: viewer, in: defaults)
        var state = AutoSkipCountdownState()
        for time in 8...26 {
            let decision = AutoSkipCountdownPolicy.advance(
                state: &state, mediaID: "episode", segment: recap, position: Double(time),
                playbackActive: true, delaySeconds: manual.delay(for: recap, configured: configured))
            check(decision == .idle && !state.isSuppressed(for: recap), "manual recap keeps its Skip action at \(time)")
        }
        check(state.activeSegment == AutoSkipSegmentKey(segment: recap), "the episode's own recap boundaries survive")
        for kind in [SkipSegment.Kind.credits, .preview] {
            let segment = SkipSegment(kind: kind, start: 60, end: 90)
            check(manual.delay(for: segment, configured: configured) == 17, "\(kind) follows the original delay")
        }
        defaults.removeObject(forKey: AutoSkipKinds.introKey(viewer))
        let inverted = AutoSkipKinds.read(profile: viewer, in: defaults)
        check(inverted.delay(for: intro(), configured: configured) == 17 &&
              inverted.delay(for: recap, configured: configured) == 0 &&
              AutoSkipSettings.delaySeconds(in: defaults) == 17, "recap opt-out leaves the custom delay intact")
    }

    private static func staleButtonOwnershipCannotAffectAnIdenticalSegment() {
        let segment = intro()
        var state = AutoSkipCountdownState()
        _ = AutoSkipCountdownPolicy.advance(
            state: &state, mediaID: "episode-A", segment: segment, position: 5,
            playbackActive: true, delaySeconds: 5
        )
        let oldEpoch = state.epoch
        _ = AutoSkipCountdownPolicy.advance(
            state: &state, mediaID: "episode-B", segment: segment, position: 5,
            playbackActive: true, delaySeconds: 5
        )
        check(!AutoSkipCountdownPolicy.isCurrent(
            state: state, mediaID: "episode-A", segment: segment, epoch: oldEpoch
        ), "an old button cannot act on an identical segment in a new episode")
        let beforeRebind = state.epoch
        AutoSkipCountdownPolicy.invalidatePending(state: &state, position: 5)
        _ = AutoSkipCountdownPolicy.advance(
            state: &state, mediaID: "episode-B", segment: segment, position: 5,
            playbackActive: true, delaySeconds: 5
        )
        check(!AutoSkipCountdownPolicy.isCurrent(
            state: state, mediaID: "episode-B", segment: segment, epoch: beforeRebind
        ), "a same-media source rebind invalidates a previously rendered button")
        check(AutoSkipCountdownPolicy.isCurrent(
            state: state, mediaID: "episode-B", segment: segment, epoch: state.epoch
        ), "the current rendered button retains its exact media and source epoch")
    }

    private static func countdownUsesFiveActivePlaybackSeconds() {
        let segment = intro()
        var state = AutoSkipCountdownState()
        let first = AutoSkipCountdownPolicy.advance(
            state: &state, mediaID: "episode-1", segment: segment, position: 5,
            playbackActive: true, delaySeconds: 5
        )
        check(first == .prompt(segment: AutoSkipSegmentKey(segment: segment), remainingSeconds: 5),
              "entry shows the full five-second prompt and does not seek immediately")

        for position in 6...9 {
            let decision = AutoSkipCountdownPolicy.advance(
                state: &state, mediaID: "episode-1", segment: segment, position: Double(position),
                playbackActive: true, delaySeconds: 5
            )
            check({ if case .prompt(_, let remaining) = decision { return remaining > 0 }; return false }(),
                  "active playback keeps the prompt visible before five seconds")
        }
        let completed = AutoSkipCountdownPolicy.advance(
            state: &state, mediaID: "episode-1", segment: segment, position: 10,
            playbackActive: true, delaySeconds: 5
        )
        if case .skip(_, let target, _) = completed {
            check(target == 42, "automatic skip fires after five active playback seconds")
        } else {
            check(false, "automatic skip fires after five active playback seconds")
        }
    }

    private static func pauseAndBufferingDoNotSpendTime() {
        let segment = intro()
        var state = AutoSkipCountdownState()
        _ = AutoSkipCountdownPolicy.advance(
            state: &state, mediaID: "episode-pause", segment: segment, position: 5,
            playbackActive: true, delaySeconds: 5
        )
        let paused = AutoSkipCountdownPolicy.advance(
            state: &state, mediaID: "episode-pause", segment: segment, position: 5,
            playbackActive: false, delaySeconds: 5
        )
        check({ if case .prompt(_, let remaining) = paused { return remaining == 5 }; return false }(),
              "paused playback leaves the countdown at five seconds")
        let buffering = AutoSkipCountdownPolicy.advance(
            state: &state, mediaID: "episode-pause", segment: segment, position: 5,
            playbackActive: false, delaySeconds: 5
        )
        check({ if case .prompt(_, let remaining) = buffering { return remaining == 5 }; return false }(),
              "buffering leaves the countdown unchanged")
    }

    private static func cancellationIsPerSegmentAndPermanentForTheMedia() {
        let segment = intro()
        var state = AutoSkipCountdownState()
        _ = AutoSkipCountdownPolicy.advance(
            state: &state, mediaID: "episode-cancel", segment: segment, position: 5,
            playbackActive: true, delaySeconds: 5
        )
        AutoSkipCountdownPolicy.cancel(state: &state, segment: segment)
        let afterCancel = AutoSkipCountdownPolicy.advance(
            state: &state, mediaID: "episode-cancel", segment: segment, position: 6,
            playbackActive: true, delaySeconds: 5
        )
        check(afterCancel == .idle, "cancel hides and suppresses the current segment prompt")
        AutoSkipCountdownPolicy.invalidatePending(state: &state, position: 5)
        let seekBack = AutoSkipCountdownPolicy.advance(
            state: &state, mediaID: "episode-cancel", segment: segment, position: 5,
            playbackActive: true, delaySeconds: 5
        )
        check(seekBack == .idle, "seeking back to a cancelled segment never auto-fires again")
    }

    private static func seekOutsideInvalidatesPendingDecision() {
        let segment = intro()
        var state = AutoSkipCountdownState()
        _ = AutoSkipCountdownPolicy.advance(
            state: &state, mediaID: "episode-seek", segment: segment, position: 5,
            playbackActive: true, delaySeconds: 5
        )
        let oldEpoch = state.epoch
        AutoSkipCountdownPolicy.invalidatePending(state: &state, position: 60)
        check(state.epoch != oldEpoch, "a manual seek advances the automatic-skip ownership epoch")
        check(AutoSkipCountdownPolicy.advance(
            state: &state, mediaID: "episode-seek", segment: nil, position: 60,
            playbackActive: true, delaySeconds: 5
        ) == .idle, "seeking outside the span invalidates the queued decision")
        let reentry = AutoSkipCountdownPolicy.advance(
            state: &state, mediaID: "episode-seek", segment: segment, position: 5,
            playbackActive: true, delaySeconds: 5
        )
        check({ if case .prompt(_, let remaining) = reentry { return remaining == 5 }; return false }(),
              "a later manual re-entry starts a fresh countdown instead of using stale elapsed time")
    }

    private static func targetEndIsClampedToDuration() {
        let segment = intro(start: 5, end: 110)
        var state = AutoSkipCountdownState()
        _ = AutoSkipCountdownPolicy.advance(
            state: &state, mediaID: "episode-end", segment: segment, position: 5,
            duration: 100, playbackActive: true, delaySeconds: 1
        )
        let decision = AutoSkipCountdownPolicy.advance(
            state: &state, mediaID: "episode-end", segment: segment, position: 6,
            duration: 100, playbackActive: true, delaySeconds: 1
        )
        if case .skip(_, let target, _) = decision {
            check(target == 100, "automatic target is clamped to the media duration")
        } else {
            check(false, "automatic target is clamped to the media duration")
        }
    }

    private static func onlyClosingCreditsMayBypassTheLastSeek() {
        let credits = SkipSegment(kind: .credits, start: 3400, end: 3437)
        check(credits.endsEpisode(duration: 3438.464), "Bedroom skip targets the next episode")
        check(credits.endsEpisode(duration: 3447), "ten seconds of tail is inclusive")
        check(!credits.endsEpisode(duration: 3447.001), "do not skip a longer post-credit scene")
        check(!credits.endsEpisode(duration: .nan), "do not advance on unknown duration")
        check(!SkipSegment(kind: .credits, start: 3400,
            end: 3437, manualOnly: true).endsEpisode(duration: 3438), "manual-only cues remain seeks")
        for kind in [SkipSegment.Kind.intro, .recap, .preview] {
            check(!SkipSegment(kind: kind, start: 3400,
                end: 3437).endsEpisode(duration: 3438), "non-credit cue remains a seek")
        }
    }

    private static func onlyFiredCreditsCanAdvanceAtEOF() {
        for kind in [SkipSegment.Kind.intro, .credits, .preview, .recap] {
            let segment = SkipSegment(kind: kind, start: 90, end: 110)
            var state = AutoSkipCountdownState()
            _ = AutoSkipCountdownPolicy.advance(
                state: &state, mediaID: "episode", segment: segment, position: 90,
                duration: 100, playbackActive: true, delaySeconds: 1
            )
            check(state.completionReason(for: "automatic-skip") == "automatic-skip", "a prompt alone cannot end the episode")
            let decision = AutoSkipCountdownPolicy.advance(
                state: &state, mediaID: "episode", segment: segment, position: 91,
                duration: 100, playbackActive: true, delaySeconds: 1
            )
            guard case .skip(_, let target, _) = decision, target == 100 else {
                check(false, "the prompt fires and clamps to the end")
                continue
            }
            let reason = kind == .credits || kind == .preview ? "automatic-credits" : "automatic-skip"
            check(state.completionReason(for: "automatic-skip") == reason, "only a fired credits or preview skip can advance")
            check(state.completionReason(for: "resume") == "resume", "a resume cannot borrow a credits decision")
            AutoSkipCountdownPolicy.invalidatePending(state: &state, position: 91)
            check(state.completionReason(for: "automatic-skip") == "automatic-skip", "an old credit cue cannot authorize a later seek")
        }
    }

    private static func sourceRebindRetainsMediaMemoryButNewMediaResetsIt() {
        let segment = intro()
        var state = AutoSkipCountdownState()
        AutoSkipCountdownPolicy.bindMedia(&state, mediaID: "episode-source-swap")
        AutoSkipCountdownPolicy.complete(state: &state, segment: segment)
        let sameMedia = AutoSkipCountdownPolicy.advance(
            state: &state, mediaID: "episode-source-swap", segment: segment, position: 5,
            playbackActive: true, delaySeconds: 5
        )
        check(sameMedia == .idle, "source rebind keeps completion memory for the same episode")

        AutoSkipCountdownPolicy.bindMedia(&state, mediaID: "episode-new")
        let newMedia = AutoSkipCountdownPolicy.advance(
            state: &state, mediaID: "episode-new", segment: segment, position: 5,
            playbackActive: true, delaySeconds: 5
        )
        check({ if case .prompt(_, let remaining) = newMedia { return remaining == 5 }; return false }(),
              "new media identity clears the prior segment memory")
    }

    private static func settingsMigrationPreservesExplicitOffAndDefaultsNewInstallsOn() {
        let suiteName = "vortx-auto-skip-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        check(AutoSkipSettings.delaySeconds(in: defaults) == 5,
              "an unconfigured install defaults to a five-second countdown")

        defaults.set(false, forKey: AutoSkipSettings.legacyKey)
        defaults.removeObject(forKey: AutoSkipSettings.delayKey)
        check(AutoSkipSettings.delaySeconds(in: defaults) == 0,
              "an explicit historical legacy Off choice migrates to Off")

        AutoSkipSettings.setDelaySeconds(10, in: defaults)
        check(AutoSkipSettings.delaySeconds(in: defaults) == 10,
              "the configured delay is persisted independently of the legacy Bool")
        for (value, expected) in [(Double.greatestFiniteMagnitude, 120.0),
                                  (-Double.greatestFiniteMagnitude, 0.0),
                                  (Double.infinity, 5.0), (Double.nan, 5.0)] {
            AutoSkipSettings.setDelaySeconds(value, in: defaults)
            check(AutoSkipSettings.delaySeconds(in: defaults) == expected,
                  "synced delay \(value) is bounded without an integer conversion trap")
        }
        defaults.removePersistentDomain(forName: suiteName)
    }
}

// Bounded source contracts for the Apple auto-skip integration.
//
// This executable intentionally avoids importing SwiftUI/AVFoundation. It protects the seams that a pure
// state-machine test cannot see: automatic skips use the seek fence, transport/source changes invalidate the
// pending decision, and the tvOS remote exposes the X action without routing it to the primary Skip action.
//
//     swiftc -parse-as-library -o /tmp/vortx-auto-skip-wiring-tests \
//         app/Tests/AutoSkipCountdownWiringContractTests.swift \
//     && /tmp/vortx-auto-skip-wiring-tests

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

@MainActor private func source(_ path: String) -> String {
    do {
        return try String(contentsOfFile: path, encoding: .utf8)
    } catch {
        failures += 1
        print("FAIL  read \(path): \(error)")
        return ""
    }
}

private func section(_ text: String, from start: String, to end: String) -> String {
    guard let startRange = text.range(of: start) else { return "" }
    let tail = text[startRange.lowerBound...]
    guard let endRange = tail.range(of: end) else { return String(tail) }
    return String(tail[..<endRange.lowerBound])
}

@main
@MainActor
enum AutoSkipCountdownWiringContractTests {
    static func main() {
        let player = source("app/Sources/PlayerScreen.swift")
        let tv = source("app/SourcesTV/TVPlayerView.swift")
        let chapter = section(tv, from: "case .chapters:\n            let chs =", to: "case .sources:")
        check(chapter.contains("closePanel()\n                    issueSeek(to: ch.start, reason: \"chapter\")"),
              "tvOS closes the chapter menu before an immediate EOF can arrive")

        for path in ["app/SourcesiOS/iOSSettingsView.swift", "app/SourcesTV/SettingsView.swift"] {
            let settings = source(path)
            check(settings.contains("AutoSkipKindToggles(core: core)"), "\(path) offers both profile choices")
            check(settings.contains("if let timing = IntroPromptControl(core: core)") &&
                  settings.contains("timing.id(profiles.activeID)"),
                  "\(path) offers this profile’s timing even with automatic skips off")
        }
        let control = source("app/Sources/Player/AutoSkipKindToggles.swift")
        let timing = section(control, from: "struct IntroPromptControl:", to: "\n}")
        check(timing.contains("PlayerAutomaticCaptionChoice.preferenceProfile(target, core: core) == profile") &&
              timing.contains("IntroPromptTiming.key(profile)") && timing.contains("IntroPromptTiming.example") &&
              timing.contains("Reset intro timing") && timing.contains(".focusSection()"),
              "timing uses a guarded profile binding, live example, reset and remote focus")
        let memory = source("app/SourcesShared/DevicePlaybackMemory.swift")
        check(memory.contains("vortx.autoSkipIntro.") && memory.contains("vortx.autoSkipRecap."),
              "account and profile changes purge both local choices")
        for text in [player, tv] {
            check(text.contains("autoSkipKinds.delay(for: segment, configured: autoSkipDelaySeconds)") &&
                  text.contains("autoSkipKinds.delay(for: skip, configured: autoSkipDelaySeconds)") &&
                  text.contains("kinds != autoSkipKinds"),
                  "the visible countdown and automatic action respect changes to the same profile choices")
            let refresh = section(text, from: "private func refreshAutoSkipSettings()", to: "private func autoSkipRemaining(")
            let previous = refresh.range(of: "let previousDelay = autoSkipKinds.delay(for: currentSkip, configured: autoSkipDelaySeconds)")
            let update = refresh.range(of: "autoSkipKinds = kinds")
            let compare = refresh.range(of: "guard kinds.delay(for: currentSkip, configured: stored) != previousDelay else { return }")
            let invalidate = refresh.range(of: "AutoSkipCountdownPolicy.invalidatePending(")
            if let previous, let update, let compare, let invalidate {
                check(previous.lowerBound < update.lowerBound && update.lowerBound < compare.lowerBound &&
                      compare.lowerBound < invalidate.lowerBound,
                      "both players remember unrelated switches without resetting the active countdown")
            } else {
                check(false, "both players compare the active marker's old and new delays before invalidating")
            }
        }

        let playerSkip = section(player, from: "private func updateCurrentSkip(at time:", to: "private func refreshSkipSegments()")
        check(playerSkip.contains("issueSeek(to: target, reason: \"automatic-skip\")"),
              "iOS automatic skips use the issueSeek choke point")
        check(!playerSkip.contains("coordinator.player?.seek(to: target)"),
              "iOS automatic skips do not bypass seek fencing")

        let tvSkip = section(tv, from: "private func updateCurrentSkip(at time:", to: "private func refreshSkipSegments()")
        check(tvSkip.contains("issueSeek(to: target, reason: \"automatic-skip\")"),
              "tvOS automatic skips use the issueSeek choke point")

        let playerIssueSeek = section(player, from: "private func issueSeek(to target:", to: "private func seekBy(_ delta:")
        let tvIssueSeek = section(tv, from: "private func issueSeek(to target:", to: "private func seek(_ delta:")
        check(playerIssueSeek.contains("AutoSkipCountdownPolicy.invalidatePending"),
              "iOS absolute transport seeks invalidate pending countdowns")
        check(tvIssueSeek.contains("AutoSkipCountdownPolicy.invalidatePending"),
              "tvOS absolute transport seeks invalidate pending countdowns")
        let tvRelativeSeek = section(tv, from: "private func seek(_ delta:", to: "/// Jump back to the very start")
        check(tvRelativeSeek.contains("AutoSkipCountdownPolicy.invalidatePending"),
              "tvOS relative transport seeks invalidate pending countdowns")

        let playerSwitch = section(player, from: "private func switchStream(to stream:", to: "private var navigationEpisodeSource")
        let tvSwitch = section(tv, from: "private func switchStream(to stream:", to: "private func nextUntriedStream()")
        check(playerSwitch.contains("AutoSkipCountdownPolicy.invalidatePending"),
              "iOS source replacement fences stale countdown telemetry")
        check(tvSwitch.contains("AutoSkipCountdownPolicy.invalidatePending"),
              "tvOS source replacement fences stale countdown telemetry")
        let playerLoad = section(player, from: "private func loadIntoPlayer(_ u:", to: "private func retryResumeTarget()")
        let tvLoad = section(tv, from: "private func loadIntoPlayer(_ url:", to: "private func resolveAndSwitchStream")
        check(playerLoad.contains("AutoSkipCountdownPolicy.invalidatePending"),
              "iOS accepted source/rebind loads fence stale countdown telemetry")
        check(tvLoad.contains("AutoSkipCountdownPolicy.invalidatePending"),
              "tvOS accepted source/rebind loads fence stale countdown telemetry")
        check(playerLoad.contains("currentSkip = nil") && playerSwitch.contains("currentSkip = nil"),
              "iOS source replacement immediately withdraws the outgoing skip segment")
        check(tvLoad.contains("currentSkip = nil") && tvSwitch.contains("currentSkip = nil"),
              "tvOS source replacement immediately withdraws the outgoing skip segment")
        check(player.contains("if hasStartedPlaying, let seg = currentSkip"),
              "iOS cannot render a skip prompt before the accepted file starts")
        let tvPill = section(tv, from: "private var skipPillSegment:", to: "private func skipPill(")
        check(tvPill.contains("guard hasStartedPlaying, !loadFailed"),
              "tvOS visible and remote skip affordances require current started playback")
        let playerManual = section(player, from: "private func skipImmediately(", to: "private func cancelAutomaticSkip(")
        check(playerManual.contains("currentSkip == segment"),
              "a stale iOS button closure cannot seek the outgoing segment")
        let tvManual = section(tv, from: "private func skipTo(", to: "private func hiddenSeek(")
        check(tvManual.contains("guard skipPillSegment == segment"),
              "a stale tvOS button closure cannot seek the outgoing segment")
        let playerCancel = section(player, from: "private func cancelAutomaticSkip(", to: "private func skipPill(")
        let tvCancel = section(tv, from: "private func cancelAutomaticSkip(", to: "private func updateCurrentSkip(")
        check(playerCancel.contains("currentSkip == segment"),
              "iOS cancellation requires the current visible segment")
        check(tvCancel.contains("guard skipPillSegment == segment"),
              "tvOS cancellation requires the current visible and remote segment")
        for (name, text) in [("iOS", player), ("tvOS", tv)] {
            check(text.contains("SegmentResolver.timeline(chapterCandidates + remote, duration: duration)") &&
                  text.contains("!skipTimeline.holdsAdvance(at: event.seconds)") &&
                  text.contains("skipTimeline.permitsHistory(at:") &&
                  text.contains("!skipTimingPending") &&
                  text.contains("!segment.manualOnly"),
                  "\(name) late scenes hold progress, watched and automatic actions")
            check(text.contains(name == "iOS" ? "skipTimeline.holdsAdvance(at: timePosClock.position)" :
                                "!skipTimeline.holdsAdvance(at: currentTime)"),
                  "\(name) upcoming scenes keep the next episode out of the skip position")
            let pill = section(text, from: "private func skipPill(", to: "\n    ///")
            check(pill.contains("let interactionMediaID = autoSkipMediaIdentity") &&
                  pill.contains("autoSkipMediaIdentity == interactionMediaID") &&
                  pill.contains("sourceSwitchGeneration == interactionSource") &&
                  pill.contains("episodeSwitchGeneration == interactionEpisode") &&
                  pill.contains("latest.kind == segment.kind") &&
                  pill.contains(name == "iOS" ? "skipImmediately(latest)" : "skipTo(latest)"),
                  "\(name) Skip uses the current marker for the same media, episode and source")
            check(pill.contains("let interactionEpoch = autoSkipCountdown.epoch") &&
                  pill.contains("AutoSkipCountdownPolicy.isCurrent(") &&
                  pill.contains("segment: segment, epoch: interactionEpoch"),
                  "\(name) X still requires the exact countdown ownership")
            let seek = section(text, from: "private func issueSeek(to target: Double, reason: String)", to: "\n    private func")
            check(section(seek, from: "let completionReason = autoSkipCountdown.completionReason(for: reason)",
                          to: "completionEvidence.noteSeek").contains("AutoSkipCountdownPolicy.invalidatePending") &&
                  seek.contains("reason: handled ? \"resume\" : completionReason, owner: seekOwner"),
                  "\(name) reads a fired credits decision before retiring it and never inherits it on resume")
            let watchCredits = section(text, from: "private func watchCredits()", to: "\n    private func")
            check(watchCredits.contains("AutoSkipCountdownPolicy.cancel") &&
                  watchCredits.contains("upNextSuppressed = true"),
                  "\(name) Watch Credits cancels both the credits skip and auto-next band")
            let update = section(text, from: "private func updateCurrentSkip(", to: "private func refreshSkipSegments()")
            check(update.contains("&& promptAvailable") &&
                  update.contains("skip?.kind != .credits || !upNextSuppressed"),
                  "\(name) hidden prompts and Watch Credits cannot spend an automatic-skip countdown")
        }

        let playerNowPlaying = section(player, from: "NowPlayingCenter.wireCommands(", to: "updateNowPlaying(at: d, force: true)")
        let tvNowPlaying = section(tv, from: "NowPlayingCenter.wireCommands(", to: "refreshNowPlaying(at: d, force: true)")
        // A second tap can move beyond the marker before the physical clock reports the first tap.
        let relative = section(playerNowPlaying, from: "seekBy: { delta in", to: "seekTo: { position in")
        let absolute = section(playerNowPlaying, from: "seekTo: { position in", to: "stepSeconds:")
        func ordered(_ body: String, _ fragments: String...) -> Bool {
            var rest = body[...]
            for fragment in fragments {
                guard let found = rest.range(of: fragment) else { return false }
                rest = rest[found.upperBound...]
            }
            return true
        }
        check(ordered(relative, "let step = playerStep(by: delta)", "let target = step?.target ?? currentTime + delta",
                      "if let visible = currentSkip, !visible.contains(target) { currentSkip = nil }",
                      "coordinator.player?.seek(to: step.target)", "coordinator.player?.seek(by: delta)") &&
              ordered(absolute, "if let visible = currentSkip, !visible.contains(position) { currentSkip = nil }",
                      "coordinator.player?.seek(to: position)"),
              "system seeks past a marker immediately retire the old Skip action")
        for (name, screen, action) in [("iOS and Mac", player, relative), ("tvOS", tv, tvRelativeSeek)] {
            let resume = section(screen, from: "private func handleDeferredResumeUserSeek(", to: "\n    }")
            check(ordered(action, "handleDeferredResumeUserSeek(.relative(delta))", "let step = playerStep(by: delta)") &&
                  ordered(resume, "currentTime = target", "currentTime = 0",
                          "if let visible = currentSkip, !visible.contains(currentTime) { currentSkip = nil }", "return true"),
                  "\(name) checks the accepted resume position before considering a jump from the previous frame")
        }
        for (name, issue) in [("iOS and Mac", playerIssueSeek), ("tvOS", tvIssueSeek)] {
            check(ordered(issue, "let mpvOwner = (coordinator.player as? MPVMetalViewController)?.activeLoadToken",
                          "let handled = handleDeferredResumeUserSeek(.absolute(target))",
                          "coordinator.player?.activeLoadToken == owner",
                          "reason == \"scrub\" || reason == \"watch-party\" || reason == \"watch-party-sync\"",
                          "PlayerSeekStep(mpvOwner: owner, destination: handled ? currentTime : target",
                          "pendingMPVPreview.begin(owner: owner)", "if handled {"),
                  "\(name) keeps the paused decoder receipt for the accepted scrub or party destination")
        }
        check(ordered(tvIssueSeek, "handleDeferredResumeUserSeek(.absolute(target))",
                      "if sharesUserSeek { shareWatchPartyControl(\"seek\", at: currentTime) }",
                      "!visible.contains(target)") &&
              ordered(absolute, "handleDeferredResumeUserSeek(.absolute(position))",
                      "publishWatchPartyControl(\"seek\", position: currentTime)", "!visible.contains(position)"),
              "system seeks during resume use the accepted position for markers and Watch Party")
        check(playerNowPlaying.contains("seekBy: { delta in") &&
              playerNowPlaying.contains("AutoSkipCountdownPolicy.invalidatePending"),
              "iOS system transport seeks invalidate countdowns")
        // tvOS routes system transport through the same user-seek choke points as the remote, so each of
        // them must retire the pending countdown before its first early return.
        let invalidatesBeforeReturning = { (body: String) -> Bool in
            guard let invalidate = body.range(of: "AutoSkipCountdownPolicy.invalidatePending"),
                  let firstReturn = body.range(of: "return") else { return false }
            return invalidate.lowerBound < firstReturn.lowerBound
        }
        check(tvNowPlaying.contains("seekBy: { delta in seek(delta) }") &&
              tvNowPlaying.contains("seekTo: { position in issueSeek(to: position, reason: \"system-seek\") }") &&
              invalidatesBeforeReturning(tvRelativeSeek) && invalidatesBeforeReturning(tvIssueSeek),
              "tvOS system transport seeks invalidate countdowns")

        check(tv.contains("if !skipActionDelayed {") &&
              tv.contains("if identity == \"skip.primary\", !skipActionDelayed, let segment = skipPillSegment") &&
              tv.contains("if skipActionDelayed || skipPillFocusedCancel"),
              "Apple TV exposes only Cancel to the remote and VoiceOver while the manual action waits")
        let tvRemote = section(tv, from: "private func handlePress(_ type:", to: "// MARK: -")
        check(tvRemote.contains("if let seg = skipPillSegment { cancelAutomaticSkip(seg) }"),
              "tvOS Back cancels and suppresses the active countdown")
        check(tvRemote.contains("if skipActionDelayed || skipPillFocusedCancel { cancelAutomaticSkip(seg) } else { skipTo(seg) }"),
              "tvOS center activates the focused Skip or X action")

        let tvAccessibility = section(tv, from: "private var remoteAccessibilityItems:", to: "private func timeString")
        check(tvAccessibility.contains("id: \"skip.cancel\""),
              "tvOS accessibility exposes a distinct cancel action")
        check(tvAccessibility.contains("identity == \"skip.cancel\""),
              "tvOS accessibility activation routes X to cancellation")
        check(tvAccessibility.contains("identity == \"skip.primary\""),
              "tvOS accessibility keeps immediate Skip as a separate action")
        let accessibilityPlay = section(tvAccessibility, from: "case \"up-next.play\":", to: "case \"up-next.credits\":")
        let accessibilityCredits = section(tvAccessibility, from: "case \"up-next.credits\":", to: "default: break")
        for (name, text) in [("Play Next", accessibilityPlay), ("Watch Credits", accessibilityCredits)] {
            check(text.contains("guard controlsHidden, upNextRemaining != nil || isCreditsUpNext else { return }"),
                  "tvOS stale accessibility \(name) requires a live Up Next band")
        }
        let catcher = section(tv, from: "func updateAccessibility(", to: "private func layoutAccessibilityControls()")
        check(catcher.contains("for element in accessibilityControls where !liveIDs.contains(element.stableID)") &&
              catcher.contains("element.activateAction = nil") && catcher.contains("element.focusAction = nil"),
              "withdrawn accessibility elements cannot retain stale activation or focus callbacks")

        check(player.contains("UserDefaults.didChangeNotification") &&
              player.contains("refreshAutoSkipSettings()"),
              "iOS player refreshes delay state after settings changes")
        check(tv.contains("UserDefaults.didChangeNotification") &&
              tv.contains("refreshAutoSkipSettings()"),
              "tvOS player refreshes delay state after settings changes")
        for (name, text) in [("iOS and Mac", player), ("tvOS", tv)] {
            let pill = section(text, from: "private func skipPill(", to: "\n    }")
            check(pill.contains("Text(segment.countdownLabel(remaining: remaining))") &&
                  pill.contains("Text(segment.label)") && !pill.contains("segment.kind.rawValue") &&
                  pill.contains(".accessibilityLabel(segment.skipNowLabel)") &&
                  pill.contains(".accessibilityLabel(segment.cancelLabel)") &&
                  pill.contains(".accessibilityHint(SkipSegment.skipHint)") &&
                  pill.contains(".accessibilityHint(SkipSegment.cancelHint)"),
                  "\(name) renders both localised skip actions and their spoken hints")
        }
        let skipItems = section(tvAccessibility, from: "if controlsHidden, let segment = skipPillSegment",
                                to: "if controlsHidden, upNextRemaining")
        check(skipItems.contains("id: \"skip.primary\", label: segment.skipNowLabel") &&
              skipItems.contains("id: \"skip.cancel\", label: segment.cancelLabel") &&
              skipItems.contains("hint: SkipSegment.skipHint") && skipItems.contains("hint: SkipSegment.cancelHint"),
              "tvOS remote VoiceOver actions mirror the two visible controls")
        check(tv.contains("private func playbackPromptButton(_ title: LocalizedStringKey") &&
              tvAccessibility.contains("label: String(localized: \"Watch Credits\")"),
              "tvOS prompt titles and the remote use the existing Watch Credits translation")

        print("")
        if failures == 0 {
            print("ALL PASS")
        } else {
            print("\(failures) FAILED")
            Foundation.exit(1)
        }
    }
}

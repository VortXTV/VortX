import Foundation

@main
private enum TVDeferredResumeRecoveryWiringContractTests {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? FileManager.default.currentDirectoryPath)
        let tv = try String(contentsOf: root.appendingPathComponent("app/SourcesTV/TVPlayerView.swift"), encoding: .utf8)
        let apple = try String(contentsOf: root.appendingPathComponent("app/Sources/PlayerScreen.swift"), encoding: .utf8)
        func body(_ start: String, _ end: String) -> String {
            guard let a = tv.range(of: start),
                  let b = tv.range(of: end, range: a.upperBound..<tv.endIndex) else {
                preconditionFailure("missing production boundary: \(start)")
            }
            return String(tv[a.lowerBound..<b.lowerBound])
        }
        let reload = body("private func reloadAtPlayhead()", "private func presentTerminalLoadFailure()")
        precondition(reload.contains("let recoveryOrigin = recoveryResumeTarget()")
                     && reload.contains("preservingAbandonedResume: true")
                     && reload.contains("resumeSeconds = recoveryOrigin")
                     && reload.contains("resumeOrigin: recoveryOrigin"),
                     "same-source replacement must consume the exact-owner proven origin, not the persistence floor")
        let reconciliation = body("private func reconcileUnavailableResume(", "private func armPostFrameResumeSeekWatchdog(")
        precondition(reconciliation.contains("watchdogStillOwnsGeneration: coordinator.player?.activeLoadToken == owner")
                     && reconciliation.contains("clearPostFrameResumeSeekWatchdog()")
                     && reconciliation.contains("inFlightSeekTarget = nil")
                     && reconciliation.contains("pendingLibmpvResumeSeek = nil"),
                     "unavailable resume must retire all pending seek state for the exact load")
        precondition(reconciliation.contains("resumeSeconds = reconciliation.presentationSeconds")
                     && reconciliation.contains("suppressedResumeFloor = max(suppressedResumeFloor ?? 0, reconciliation.persistenceFloorSeconds)"),
                     "recovery target and persistence floor must remain separate")
        precondition(reconciliation.contains("if permitsDecoderResumeSeek {")
                     && reconciliation.contains("seekForResume(to: reconciliation.presentationSeconds + 0.1)"),
                     "the bounded recovery nudge cannot seek a known non-seekable mpv mount")
        let firstFrame = body("if let t = pendingLibmpvResumeSeek", "// FIRST-FRAME COMMIT")
        precondition(firstFrame.contains("if permitsDecoderResumeSeek {")
                     && firstFrame.contains("reconcileUnavailableResume(target: t, actualPosition: d, owner: event.loadToken)"),
                     "first-frame admission must not blindly apply an unavailable saved offset")
        let accepted = body("if let issuedToken {\n            cancelEmptySourceRecovery()", "if pendingAdvance != nil")
        precondition(accepted.contains("DeferredResumeSeekReconciliationPolicy.afterAdmission(")
                     && accepted.contains("preservingSourceChain: preservingAbandonedResume")
                     && accepted.contains("resetRawPosition(owner: issuedToken)")
                     && accepted.contains("pendingResumeSurfaceTransfer = nil")
                     && accepted.contains("isSeekable = true"),
                     "only native admission transfers or retires recovery authority and resets old position evidence")
        let manual = body("private func cancelPendingLibmpvResumeForUserSeek()", "/// Returns true when input")
        precondition(manual.range(of: "retireAbandonedResumeForUserSeek()")!.lowerBound
                     < manual.range(of: "guard let oldTarget else")!.lowerBound,
                     "an explicit user destination must retire abandonment even after its timer is gone")
        let late = body("private func maybeResume()", "private func holdsSeekProgress(")
        let progress = body("private func holdsSeekProgress(", "private func admittedStopPosition(")
        precondition(late.contains("else if hasStartedPlaying, let player = coordinator.player, let owner = player.activeLoadToken")
                     && late.contains("player.seekForResume(to: target)")
                     && late.contains("armPostFrameResumeSeekWatchdog(target: target, owner: owner)")
                     && manual.contains("appliedResume = true"),
                     "duration can arrive after episode commit, and a prior user seek must win")
        precondition(progress.contains("!appliedResume && (resumeSeconds ?? 0) > 5")
                     && progress.contains("postFrameResumeSeekWatchdogOwner == owner")
                     && progress.contains("pendingLibmpvResumeSeek != nil"),
                     "the first ticks cannot replace a saved spot before its jump settles")
        for client in [tv, apple] {
            precondition(client.components(separatedBy: "nextButton: intent.direction == .next").count == 3
                         && client.contains("inheritedBudget: resolutionBudget, nextButton: nextButton")
                         && client.contains("episodeStart.shouldResume(resolutionBudget, nextButton: nextButton)"),
                         "Next and Previous retain distinct starts across both inventory and preload waits")
        }
        precondition(tv.contains("pendingAdvance?.resumeEpisode == true ? localPreparedResumeOffset(for: newMeta) : 0")
                     && tv.contains("if pendingAdvance?.resumeEpisode == true {")
                     && tv.components(separatedBy: "resumeSeconds = resolvedResume").count == 3,
                     "prepared and freshly resolved episodes use the selected start")
        let seekability = body("case MPVProperty.seekable:", "case MPVProperty.videoParamsSigPeak:")
        precondition(seekability.contains("loadToken == coordinator.player?.activeLoadToken"),
                     "an old source cannot change the new mount's runtime seekability")
        precondition(apple.contains("midPlayFailureResume = reconciliation.presentationSeconds")
                     && apple.contains("DecoderResumeSeekabilityPolicy.permitsSeek("),
                     "phone/Mac must also retire the abandoned logical target and protect non-seekable nudges")
        precondition(apple.contains("let target = RetryResumeTargetPolicy.target(")
                     && apple.contains("return DeferredResumeSeekReconciliationPolicy.recoveryOrigin(")
                     && apple.contains("abandonmentOwnerIsCurrent: abandonedResumeRecovery?.owner == activeLoadToken"),
                     "phone/Mac same-source retries cannot re-arm the saved floor after owned abandonment")
        precondition(apple.contains("abandonedResumeRecovery = nil")
                     && apple.contains("guard let armedToken = coordinator.player?.activeLoadToken else { return }")
                     && apple.contains("seekAfterFirstFrame(to: t, actualPosition: d, owner: event.loadToken)")
                     && apple.contains("seekAfterFirstFrame(to: initialResume, actualPosition: actualPosition, owner: loadToken)")
                     && apple.contains("guard coordinator.player?.activeLoadToken == owner else { return }")
                     && apple.contains("reconcileUnavailableResume(target: target, actualPosition: actualPosition, owner: owner)"),
                     "phone/Mac retirement and first-frame checks share the exact load ownership")
        var additionalChecks = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            precondition(condition(), message)
            additionalChecks += 1
        }
        let retryStart = apple.range(of: "private func loadRetryIntoPlayer(")!.lowerBound
        let retryEnd = apple.range(of: "return issuedToken", range: retryStart..<apple.endIndex)!.lowerBound
        let retryBody = apple[retryStart..<retryEnd]
        let admission = retryBody.range(of: ") else { return nil }")!
        let discard = retryBody.range(of: "pendingLibmpvResumeSeek = nil")!
        let newTicket = retryBody.range(of: "allowShortResume: resumeTarget <= 5, retryOwner: issuedToken")!
        check(admission.upperBound <= discard.lowerBound && discard.upperBound <= newTicket.lowerBound
              && retryBody[discard.upperBound..<newTicket.lowerBound].contains("appliedInitialResume = true")
              && retryBody[discard.upperBound..<newTicket.lowerBound].contains("deferredResumeAttempt.invalidate()"),
              "only accepted retries retire both launch paths before scheduling a replacement")
        check(apple.contains("if let retryOwner, coordinator.player?.activeLoadToken != retryOwner")
              && apple.contains("seekAfterFirstFrame(to: target, actualPosition: actualPosition, owner: retryOwner)"),
              "a warm replacement never masquerades as a viewer seek or retargets a later load")
        check(apple.contains("completionEvidence.observedDuration(owner: retryOwner)")
              && apple.contains("mpv.durationForPausedRecovery(owner: retryOwner) != nil")
              && apple.contains("resumeDuration = mpv.editionDurationSeconds()")
              && apple.contains("engineDurationSeconds: retryOwner == nil ? coordinator.player?.editionDurationSeconds() ?? 0 : 0"),
              "a retired duration cannot reject or admit the replacement retry")
        let retryTarget = body("private func recoveryResumeTarget(", "/// The shared mid-play same-engine reload")
        check(retryTarget.contains("confirmedRawPosition(owner: owner)")
              && retryTarget.contains("abandonmentOwnerIsCurrent: abandonedResumeRecovery?.owner == owner"),
              "every TV recovery target consumes only this mount's confirmed position and retirement")
        let freshLink = body("private func recoverCurrentNativeDebridLink(", "/// Compatibility spelling retained")
        check(freshLink.contains("let resume = recoveryResumeTarget()")
              && freshLink.contains("preservingAbandonedResume: true")
              && freshLink.contains("recoveryOwner: retryToken"),
              "fresh provider links must transfer retirement even after invalidating the outgoing token")
        let failure = body("private func handleMidPlayFailure(", "private func handleLoadFailure(")
        check(failure.contains("recoveryResumeTarget(confirmedPositionOverride: resumeOverride)"),
              "mid-play failure uses the same authority, with proven EOF position overrides retained")
        let retry = body("private func retryLoad(", "private func handleLiveStreamEOF()")
        check(retry.contains("let resume = replayingEpisode ? 0 : (trailerRetry?.position ?? recoveryResumeTarget())")
              && retry.contains("resumeOrigin: resume, preservingAbandonedResume: true")
              && retry.contains("recoveryOwner: recoveryOwner, audioRecoveryOwner: recoveryOwner"),
              "repeated pre-frame retries cannot revive the saved floor")
        let foreground = body("private func healLoopbackMountOnForeground(", "private func resumeSurfaceContext(")
        check(foreground.contains("let resume = recoveryResumeTarget()")
              && foreground.contains("preservingAbandonedResume: true"),
              "foreground loopback replacement transfers the same-source retirement")
        let demote = body("private func demoteAVPlayerToMPV()", "private func awaitReplacementMPVMount(")
        check(demote.range(of: "reconcileResume = recoveryResumeTarget()")!.lowerBound
              < demote.range(of: "retiringAVPlayer.stopForMPVFallback()")!.lowerBound
              && demote.range(of: "prepareResumeSurfaceTransfer(engine: .libmpv")!.lowerBound
              < demote.range(of: "retiringAVPlayer.stopForMPVFallback()")!.lowerBound,
              "demotion chooses and captures the owned origin before stop clears the retiring token")
        check(demote.contains("adoptResumeSurfaceIfCurrent(loadToken: mpvToken)"),
              "a proven replacement mount can adopt even before any property callback")
        let engineSwitch = body("private func performPlayerEngineSwitch(", "private func showEngineNote(")
        check(engineSwitch.range(of: "prepareResumeSurfaceTransfer(")!.lowerBound
              < engineSwitch.range(of: "coordinator.player?.stop()")!.lowerBound,
              "user engine changes carry retirement before tearing down the old surface")
        let property = body("private func handleProperty(", "case MPVProperty.pausedForCache:")
        check(property.range(of: "adoptResumeSurfaceIfCurrent(loadToken: loadToken)")!.lowerBound
              < property.range(of: "completionEvidence.begin(")!.lowerBound,
              "any first exact-token callback adopts before completion, asset or error handling")
        let time = body("case MPVProperty.timePos:", "// FIRST-FRAME COMMIT")
        check(time.range(of: "lastRawTimePosOwner = event.loadToken")!.lowerBound
              < time.range(of: "if let t = pendingLibmpvResumeSeek")!.lowerBound,
              "first-frame reconciliation reads the incoming mount's tick, not an outgoing position")
        let adoption = body("private func adoptResumeSurfaceIfCurrent(", "private func prepareResumeSurfaceTransfer(")
        check(adoption.contains("consumeSurfaceTransfer(")
              && adoption.contains("lastRawTimePosOwner != loadToken || lastRawTimePosMountGeneration != mountGeneration"),
              "late mount receipts are idempotent and same-token item generations invalidate old raw telemetry")
        let retire = body("private func retireAbandonedResumeForUserSeek()", "private func cancelPendingLibmpvResumeForUserSeek()")
        check(retire.contains("floorAfterUserSeek(") && retire.contains("pendingResumeSurfaceTransfer = nil"),
              "manual seeking retires both the automatic target's floor eligibility and pending engine transfers")
        check(apple.contains("retryResumeTarget(confirmedPositionOverride: resumeOverride)")
              && apple.contains("preservingAbandonedResume: true, recoveryOwner: recoveryOwner")
              && apple.contains("recoveryOwner: retryLoadToken"),
              "phone/Mac automatic failures, retries and fresh links use the same fenced recovery authority")
        check(apple.contains("lastRawTimePosOwner != loadToken || lastRawTimePosMountGeneration != mountGeneration")
              && apple.contains("prepareResumeSurfaceTransfer(engine: .libmpv, origin: resume)")
              && apple.contains("adoptResumeSurfaceIfCurrent(loadToken: token)"),
              "phone/Mac surface remounts cannot leak raw positions or revive retired automatic seeks")
        check(tv.contains("floorAfterAutomaticResume(") && apple.contains("floorAfterAutomaticResume("),
              "satisfied low replacement origins cannot silently clear the saved Continue Watching floor")
        check(tv.contains("persistenceFloorForSourceReplacement(")
              && apple.contains("persistenceFloorForSourceReplacement(")
              && tv.contains("recoveryEligibleFloor(") && apple.contains("recoveryEligibleFloor("),
              "source hops retain same-episode progress without granting the retired floor playback authority")
        let terminal = body("private func presentTerminalLoadFailure()", "private func startLoadTimeout()")
        check(terminal.range(of: "terminalRetiredAssetSanityOwner = owner")!.lowerBound
              < terminal.range(of: "coordinator.player?.stop()")!.lowerBound
              && retry.contains("recoveryOwner: recoveryOwner")
              && retryTarget.contains("activeLoadToken ?? terminalRetiredAssetSanityOwner"),
              "TV terminal Retry retains and passes the exact stopped owner until new admission")
        check(apple.contains("activeLoadToken ?? terminalRetiredAssetSanityOwner")
              && apple.contains("resumeTarget: resume,\n            recoveryOwner: recoveryOwner"),
              "phone/Mac terminal Retry passes its recorded owner rather than dropping retirement on admission")
        check(retire.contains("retiredResumePersistenceFloor = nil")
              && tv.contains("let unresolvedResumeTarget = sameEpisode ? inFlightSeekTarget : nil"),
              "manual intent retires media-only protection and a new episode never inherits the old seek")
        check(tv.contains("defer { if initialResumeLookup?.id == lookup { initialResumeLookup = nil } }")
              && tv.contains("initialResumeLookup?.id == lookup, awaitingAccountResume")
              && tv.contains("session == playbackSessionID, curURL == initialResumeLookup?.route, curMeta == m")
              && tv.contains("persistenceBlockedForExit = hasUncommittedIssuedMedia || awaitingAccountResume")
              && tv.contains("if !downloadHandoffProgressFlushed, !persistenceBlockedForExit"),
              "an older account lookup must neither release the new hold nor save the opening tick on Back")
        let earlySeek = body("private func handleDeferredResumeUserSeek(", "let decision = DeferredResumeUserSeekPolicy.decision(")
        check(earlySeek.contains("initialResumeLookup?.step = step")
              && earlySeek.contains("startLoadTimeout()")
              && earlySeek.contains("resumeSeconds = max(0, value)")
              && tv.contains("let step = initialResumeLookup?.step ?? 0")
              && tv.contains("let stopped = initialResumeLookup?.interruptedAt ?? 0")
              && tv.contains("let requested = origin + step"),
              "before AV or Aether mounts, taps need an origin and a fresh load timeout")
        check(accepted.contains("bindInitialResume(to: url, live: live, continuing: continuingInitialPlayback || preservingAbandonedResume)")
              && tv.contains("continuingInitialPlayback: sameEpisode && !userInitiated && edition != .restart")
              && tv.contains("if !live, pendingAdvance == nil, continuing, awaitingAccountResume")
              && tv.contains("else if live || pendingAdvance != nil || initialResumeLookup?.route != url")
              && !accepted.contains("cancelEmptySourceRecovery()\n            initialResumeLookup = nil"),
              "only same-episode recovery may transfer the lookup to a new address")
        check(tv.contains("else if startFromZero || isCurrentLiveStream")
              && tv.contains("!loadFailed, !isCurrentLiveStream,")
              && tv.contains("session == playbackSessionID, curURL == initialResumeLookup?.route, curMeta == m,")
              && !tv.contains("!loadFailed, pendingAdvance == nil, !switchingEpisode, !isCurrentLiveStream")
              && tv.contains("resumeSeconds == 0 && ((hasStartedPlaying && (step != 0 || stopped > currentTime)) || isReplacingDeadLink)")
              && tv.contains("max(currentTime, stopped)")
              && tv.contains("initialResumeLookup?.interruptedAt = resume")
              && tv.contains("issueSeek(to: target, reason: \"relative\")"),
              "a running title without a saved spot applies the accumulated taps to the playhead")
        check(earlySeek.contains("case .relative(let delta) = intent, !isCurrentLiveStream, pendingLibmpvResumeSeek == nil")
              && earlySeek.contains("let target = max(0, saved + delta)")
              && earlySeek.contains("resumeSeconds = target")
              && earlySeek.contains("assetSanityAttempt.owner == owner")
              && earlySeek.contains("assetSanityRequestedResume = target"),
              "a relative tap before duration moves the unissued saved spot for this load")
        check(earlySeek.contains("let mountedOrigin = isAetherEngineActive")
              && earlySeek.contains("remuxStartupSignal.pendingOrMounted == true")
              && earlySeek.contains("mountedOrigin && appliedResume && !hasStartedPlaying")
              && earlySeek.contains("if mountedOrigin {\n                appliedResume = true")
              && earlySeek.contains("coordinator.player?.seek(to: target)"),
              "relative taps retarget the mounted origin before the first frame, even when repeated")
        let cold = body("private func startLibmpvResumeWatchdog(", "private func retireAbandonedResumeForUserSeek(")
        let copy = body("private func untriedResume(", "/// The shared mid-play same-engine reload")
        check(cold.contains("guard earlySeekOwner != armedToken else { return }")
              && tv.contains("if !hasStartedPlaying { earlySeekOwner = coordinator.player?.activeLoadToken }"),
              "the cold timer must not discard a jump made before the first picture")
        check(cold.contains("currentTime = 0") && cold.contains("inFlightSeekTarget = nil")
              && cold.contains("untriedOnCopy: currentTarget"),
              "the fallback measures incoming data from zero and keeps the untried position")
        check(copy.contains("link != (curURL ?? url)") && copy.contains("fallback.owner == owner")
              && copy.contains("media == resumeMediaIdentity(sourceTargetMeta)")
              && copy.contains("retiredResumePersistenceFloor?.media == media"),
              "only another link for the same item can try the unopened position")
        check(tv.contains("untriedResume(on: fresh.url)") && tv.contains("untriedResume(on: newURL)"),
              "both a fresh address and a different release can reach the untried position")
        let watchdog = body("private func armPostFrameResumeSeekWatchdog(", "private func stopTrailerResume(")
        check(watchdog.contains("postFrameResumeSeekWatchdogTarget == target")
              && watchdog.contains("postFrameResumeSeekWatchdogOwner == owner")
              && watchdog.contains("let position = confirmedRawPosition(owner: owner)")
              && watchdog.contains("delay = 0.5")
              && watchdog.components(separatedBy: "finishUnconfirmedResume(target: target, position: position)").count == 3
              && watchdog.contains("!position.isFinite || position < target - inFlightSeekSnapRadius")
              && tv.contains("d >= target - inFlightSeekSnapRadius"),
              "late arrival and expired tickets release the current hold without losing an unproven spot")
        let leave = body("private func leavePlayback()", "private func maybeResume()")
        let settled = body("private func settlePostFrameResumeSeekIfOwned(", "private var permitsDecoderResumeSeek")
        let releaseSnap = "if inFlightSeekTarget == target { inFlightSeekTarget = nil }"
        check(settled.contains(releaseSnap) && watchdog.contains(releaseSnap),
              "both a late tick and the watchdog must unblock stall recovery for that seek")
        let disappear = body("private func handlePlayerDisappear()", "private func flushExitProgress(")
        check(watchdog.contains("postFrameResumeSeekWatchdogOwner == owner, let target = postFrameResumeSeekWatchdogTarget")
              && watchdog.contains("suppressedResumeFloor = max(suppressedResumeFloor ?? 0, target)")
              && watchdog.contains("preserveUnsettledResume(owner: owner)")
              && disappear.contains("preserveUnsettledResume(owner: integrityOwner)")
              && leave.range(of: "preserveUnsettledResume(owner: exitLoadToken)")!.lowerBound
              < leave.range(of: "clearPostFrameResumeSeekWatchdog()")!.lowerBound
              && leave.range(of: "clearPostFrameResumeSeekWatchdog()")!.lowerBound
              < leave.range(of: "let exitStopPosition = admittedStopPosition(")!.lowerBound,
              "Back protects the active unlanded target before retiring it and saving the stop position")
        print("TVDeferredResumeRecoveryWiringContractTests: \(11 + additionalChecks)/\(11 + additionalChecks) passed")
    }
}

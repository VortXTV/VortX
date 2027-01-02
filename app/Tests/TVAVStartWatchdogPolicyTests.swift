// Executable harness for the shared Apple AVPlayer startup-watchdog phase transition.
// Run with: bash scripts/test-apple-playback-recovery.sh
//
// This exercises the production decision, not a mirrored test implementation. Boundary pairs make changing
// either timeout or reverting to a one-shot mount sample fail loudly.

import Foundation

private typealias Policy = AppleAVStartWatchdogPolicy
private typealias Signal = AVPlayerRemuxStartupSignal
private typealias StartPolicy = ApplePlaybackStartPolicy

@MainActor private var failures = 0

@MainActor
private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() {
        print("PASS  \(name)")
    } else {
        failures += 1
        print("FAIL  \(name)")
    }
}

private func decision(
    elapsed: Double,
    signal: Signal,
    surfaceExpected: Bool = false,
    ownerCurrent: Bool = true,
    directTimeout: Double,
    remuxAttachTimeout: Double
) -> Policy.AwaitingMountDecision {
    Policy.awaitingMountDecision(
        elapsed: elapsed,
        ownerCurrent: ownerCurrent,
        remuxMounted: signal.mounted,
        remuxExpected: surfaceExpected || signal.pendingOrMounted,
        directTimeout: directTimeout,
        remuxAttachTimeout: remuxAttachTimeout)
}

@main
private enum TVAVStartWatchdogPolicyTests {
    @MainActor
    static func main() {
        let directTimeout = 10.0
        let controlResourceTimeout = 15.0
        let signallingTimeout = 12.0
        let remuxAttachTimeout = Policy.remoteAttachTimeout(
            controlResourceTimeout: controlResourceTimeout,
            signallingTimeout: signallingTimeout)
        check(
            "attach budget: covers resource, signalling and scheduling margin",
            remuxAttachTimeout == 30)
        check(
            "attach budget: clamps invalid stage budgets without losing the margin",
            Policy.remoteAttachTimeout(
                controlResourceTimeout: -1,
                signallingTimeout: -1) == Policy.remoteAttachSchedulingMarginSeconds)
        let directSignal = Signal(
            itemGeneration: 1,
            pendingGeneration: nil,
            mounted: false)

        var native = Policy.NativePreflightState()
        native.begin(generation: 9)
        var nativeClock = Policy.NativeDecodeClock(uptime: 100, activeTime: 100)
        let preparing = native.currentPhase(generation: 9, terminal: false)
        check("native preflight: metadata is not charged as decoding", Policy.awaitingMountDecision(
            elapsed: 10.25, ownerCurrent: true, remuxMounted: false, remuxExpected: false,
            directTimeout: 10, remuxAttachTimeout: 30, nativePhase: preparing,
            nativeDecodeElapsed: nativeClock.elapsed(phase: preparing, uptime: 110, activeTime: 110)) == .keepWaiting)
        native.didAttach(generation: 8, uptime: 110)
        check("native preflight: stale generation cannot publish attach", native.phase == preparing)
        native.didAttach(generation: 9, uptime: 110.25)
        let attached = native.phase
        check("native decode: first sample excludes real pre-attach time",
              nativeClock.elapsed(phase: attached, uptime: 110.5, activeTime: 110.5) == 0.25)
        native.didAttach(generation: 9, uptime: 115)
        check("native decode: repeated completion cannot restart attachment epoch", native.phase == attached)
        check("native decode: unchanged active clock pauses deadline",
              nativeClock.elapsed(phase: attached, uptime: 410.5, activeTime: 110.5) == 0.25)
        let justBefore = nativeClock.elapsed(phase: attached, uptime: 420.249, activeTime: 120.249)
        check("native decode: original ten-second boundary waits just before", Policy.awaitingMountDecision(
            elapsed: 320.249, ownerCurrent: true, remuxMounted: false, remuxExpected: false,
            directTimeout: 10, remuxAttachTimeout: 30, nativePhase: attached,
            nativeDecodeElapsed: justBefore) == .keepWaiting)
        let atBoundary = nativeClock.elapsed(phase: attached, uptime: 420.25, activeTime: 120.25)
        check("native decode: original ten-second boundary still demotes", Policy.awaitingMountDecision(
            elapsed: 320.25, ownerCurrent: true, remuxMounted: false, remuxExpected: false,
            directTimeout: 10, remuxAttachTimeout: 30, nativePhase: attached,
            nativeDecodeElapsed: atBoundary) == .demote)
        check("native decode: source retirement overrides healthy phase", Policy.awaitingMountDecision(
            elapsed: 0, ownerCurrent: false, remuxMounted: false, remuxExpected: false,
            directTimeout: 10, remuxAttachTimeout: 30, nativePhase: attached,
            nativeDecodeElapsed: 0) == .cancel)
        check("native decode: current item generation must still match",
              native.currentPhase(generation: 10, terminal: false) == .retired)
        check("native decode: terminal receipt retires phase",
              native.currentPhase(generation: 9, terminal: true) == .retired)
        native.retire()
        native.didAttach(generation: 9, uptime: 999)
        check("native decode: stop cannot be revived by late attachment", native.phase == .retired)
        check("native decode: retired watchdog cancels", Policy.awaitingMountDecision(
            elapsed: 1000, ownerCurrent: true, remuxMounted: false, remuxExpected: false,
            directTimeout: 10, remuxAttachTimeout: 30, nativePhase: native.phase) == .cancel)
        var pausedAttachClock = Policy.NativeDecodeClock(uptime: 0, activeTime: 0)
        check("native decode: attach during pause cannot bill earlier active time",
              pausedAttachClock.elapsed(phase: .attached(generation: 1, uptime: 5),
                                        uptime: 100, activeTime: 3) == 0)
        check("native decode: play after paused attach receives the full decode opportunity",
              pausedAttachClock.elapsed(phase: .attached(generation: 1, uptime: 5),
                                        uptime: 109.999, activeTime: 12.999)! < 10)

        // Direct/native AVPlayer retains the old short deadline exactly.
        check("direct: initial signal is not pending", !directSignal.pendingOrMounted)
        check(
            "direct: just before 10s keeps waiting",
            decision(
                elapsed: directTimeout - 0.001,
                signal: directSignal,
                directTimeout: directTimeout,
                remuxAttachTimeout: remuxAttachTimeout
            ) == .keepWaiting
        )
        check(
            "direct: exactly 10s demotes",
            decision(
                elapsed: directTimeout,
                signal: directSignal,
                directTimeout: directTimeout,
                remuxAttachTimeout: remuxAttachTimeout
            ) == .demote
        )

        // A route known by the surface to require a remux keeps the bounded attach grace.
        check(
            "expected remux: exactly 10s keeps waiting for async attach",
            decision(
                elapsed: directTimeout,
                signal: directSignal,
                surfaceExpected: true,
                directTimeout: directTimeout,
                remuxAttachTimeout: remuxAttachTimeout
            ) == .keepWaiting
        )

        // The raw item starts direct. At t=1 its -11828 handler retries through hosted plain remux under the
        // same logical load token and a new item generation. Polling the engine signal must observe that change.
        var retrySignal = Signal(
            itemGeneration: 2,
            pendingGeneration: 2,
            mounted: false)
        check("dynamic retry: pending signal appears at t=1", retrySignal.pendingOrMounted)
        check(
            "dynamic retry: t=1 remains inside the direct budget",
            decision(
                elapsed: 1,
                signal: retrySignal,
                directTimeout: directTimeout,
                remuxAttachTimeout: remuxAttachTimeout
            ) == .keepWaiting
        )
        check(
            "dynamic retry: pending at exactly 10s keeps attach grace",
            decision(
                elapsed: directTimeout,
                signal: retrySignal,
                directTimeout: directTimeout,
                remuxAttachTimeout: remuxAttachTimeout
            ) == .keepWaiting
        )
        retrySignal = Signal(
            itemGeneration: 2,
            pendingGeneration: 2,
            mounted: true)
        check(
            "dynamic retry: attach at 10.5s transitions to progress monitoring",
            decision(
                elapsed: directTimeout + 0.5,
                signal: retrySignal,
                directTimeout: directTimeout,
                remuxAttachTimeout: remuxAttachTimeout
            ) == .monitorRemux
        )

        // A mount that never appears remains bounded and cannot turn into the 120-second progress ceiling.
        let pendingSignal = Signal(
            itemGeneration: 2,
            pendingGeneration: 2,
            mounted: false)
        check(
            "pending remux: just before attach deadline keeps waiting",
            decision(
                elapsed: remuxAttachTimeout - 0.001,
                signal: pendingSignal,
                directTimeout: directTimeout,
                remuxAttachTimeout: remuxAttachTimeout
            ) == .keepWaiting
        )
        check(
            "pending remux: no attach at exact derived deadline demotes",
            decision(
                elapsed: remuxAttachTimeout,
                signal: pendingSignal,
                directTimeout: directTimeout,
                remuxAttachTimeout: remuxAttachTimeout
            ) == .demote
        )

        // Runtime mount truth wins at every boundary, including the final poll at the attach deadline.
        let mountedSignal = Signal(
            itemGeneration: 3,
            pendingGeneration: nil,
            mounted: true)
        check(
            "runtime mount: exact attach deadline still transitions instead of demoting",
            decision(
                elapsed: remuxAttachTimeout,
                signal: mountedSignal,
                directTimeout: directTimeout,
                remuxAttachTimeout: remuxAttachTimeout
            ) == .monitorRemux
        )
        check(
            "runtime mount: unexpected remux also transitions",
            decision(
                elapsed: directTimeout,
                signal: mountedSignal,
                directTimeout: directTimeout,
                remuxAttachTimeout: remuxAttachTimeout
            ) == .monitorRemux
        )

        // The pending stamp belongs to item generation 2. Generation 3 is a fresh direct item, so that old
        // stamp cannot grant attach grace. The old watchdog also loses authority with its logical load token.
        let stalePendingSignal = Signal(
            itemGeneration: 3,
            pendingGeneration: 2,
            mounted: false)
        check("stale generation: pending signal is ignored", !stalePendingSignal.pendingOrMounted)
        check(
            "stale generation: current direct load still demotes at 10s",
            decision(
                elapsed: directTimeout,
                signal: stalePendingSignal,
                directTimeout: directTimeout,
                remuxAttachTimeout: remuxAttachTimeout
            ) == .demote
        )
        check(
            "stale owner: old pending watchdog cannot extend the new load",
            decision(
                elapsed: directTimeout,
                signal: pendingSignal,
                ownerCurrent: false,
                directTimeout: directTimeout,
                remuxAttachTimeout: remuxAttachTimeout
            ) == .cancel
        )
        check(
            "stale owner: old pending watchdog cannot demote the new load",
            decision(
                elapsed: remuxAttachTimeout,
                signal: pendingSignal,
                ownerCurrent: false,
                directTimeout: directTimeout,
                remuxAttachTimeout: remuxAttachTimeout
            ) == .cancel
        )

        for requiresFrame in [true, false] {
            let obscured = StartPolicy.AVPlayerEvidence(
                requiresVideoFrame: requiresFrame, renderedVideoFrame: true,
                settledNativeClockAdvanced: true, outputObscured: true)
            check("restricted output cannot commit a start using a clock or stale frame",
                  !StartPolicy.hasStarted(positionSeconds: 15, avPlayerEvidence: obscured))
        }

        let videoWaiting = StartPolicy.AVPlayerEvidence(
            requiresVideoFrame: true, renderedVideoFrame: false, settledNativeClockAdvanced: false)
        let videoRendered = StartPolicy.AVPlayerEvidence(
            requiresVideoFrame: true, renderedVideoFrame: true, settledNativeClockAdvanced: false)
        check(
            "first frame: AVPlayer render proof commits playback while its clock is still zero",
            StartPolicy.hasStarted(positionSeconds: 0, avPlayerEvidence: videoRendered)
        )
        check(
            "first frame: zero without render proof remains unstarted",
            !StartPolicy.hasStarted(positionSeconds: 0, avPlayerEvidence: videoWaiting)
        )
        check(
            "first frame: positive libmpv time still commits without AVPlayer proof",
            StartPolicy.hasStarted(positionSeconds: 0.001)
        )
        check(
            "regression: remux source origin is not a rendered AVPlayer frame",
            !StartPolicy.hasStarted(positionSeconds: 120, avPlayerEvidence: videoWaiting)
        )
        check(
            "regression: pending AVPlayer replacement keeps first-frame ownership before picture",
            StartPolicy.shouldIgnoreIssuedAdvanceTick(
                positionSeconds: 120, avPlayerEvidence: videoWaiting)
        )
        check(
            "pending advance: zero-clock AVPlayer frame reaches first-frame commit",
            !StartPolicy.shouldIgnoreIssuedAdvanceTick(
                positionSeconds: 0,
                avPlayerEvidence: videoRendered)
        )
        check(
            "pending advance: zero-clock tick without render proof remains ignored",
            StartPolicy.shouldIgnoreIssuedAdvanceTick(
                positionSeconds: 0,
                avPlayerEvidence: videoWaiting)
        )
        check("first frame: known video cannot start from audio/native-clock progress alone",
            !StartPolicy.hasStarted(positionSeconds: 120.25, avPlayerEvidence: .init(
                requiresVideoFrame: true, renderedVideoFrame: false, settledNativeClockAdvanced: true)))
        check("first frame: optimistic seek cannot start even with picture evidence",
            !StartPolicy.hasStarted(positionSeconds: 120, positionSettled: false, avPlayerEvidence: videoRendered))
        let rawSeekPending = StartPolicy.AVPlayerEvidence(requiresVideoFrame: true,
            renderedVideoFrame: true, settledNativeClockAdvanced: false, positionSettled: false)
        check("queued settled event: current pre-start seek cannot commit even with picture evidence",
            !StartPolicy.hasStarted(positionSeconds: 120, positionSettled: true, avPlayerEvidence: rawSeekPending)
                && StartPolicy.shouldIgnoreIssuedAdvanceTick(
                    positionSeconds: 120, positionSettled: true, avPlayerEvidence: rawSeekPending))
        check("first frame: unsettled libmpv target cannot start",
            !StartPolicy.hasStarted(positionSeconds: 120, positionSettled: false))
        check("first frame: libmpv zero and invalid positions remain unstarted",
            !StartPolicy.hasStarted(positionSeconds: 0)
                && !StartPolicy.hasStarted(positionSeconds: .nan, avPlayerEvidence: videoRendered)
                && !StartPolicy.hasStarted(positionSeconds: .infinity, avPlayerEvidence: videoRendered)
                && !StartPolicy.hasStarted(positionSeconds: -1, avPlayerEvidence: videoRendered))

        var startupClock = StartPolicy.NativeClockProgress()
        startupClock.reset(generation: 1)
        startupClock.observe(generation: 1, playerSeconds: 120, transportRunning: true, positionSettled: true)
        check("direct audio/HLS: initial positive native position is not advancement",
            !startupClock.hasAdvanced(generation: 1))
        startupClock.observe(generation: 1, playerSeconds: 120, transportRunning: true, positionSettled: true)
        check("direct audio/HLS: frozen positive native position remains unstarted",
            !StartPolicy.hasStarted(positionSeconds: 120, avPlayerEvidence: .init(
                requiresVideoFrame: false, renderedVideoFrame: false,
                settledNativeClockAdvanced: startupClock.hasAdvanced(generation: 1))))
        startupClock.observe(generation: 1, playerSeconds: 120.25, transportRunning: true, positionSettled: true)
        check("direct audio/HLS: settled native advancement starts without video track metadata",
            StartPolicy.hasStarted(positionSeconds: 120.25, avPlayerEvidence: .init(
                requiresVideoFrame: false, renderedVideoFrame: false,
                settledNativeClockAdvanced: startupClock.hasAdvanced(generation: 1))))
        check("PiP/background: existing exact-item picture proof does not require native-clock progress",
            StartPolicy.hasStarted(positionSeconds: 0, avPlayerEvidence: videoRendered))

        // URL and logical load token can remain the same during an HDR-item replacement. The item
        // generation must retire both the already-latched progress and any delayed old observer tick.
        startupClock.reset(generation: 2)
        startupClock.observe(generation: 1, playerSeconds: 121, transportRunning: true, positionSettled: true)
        check("same-URL/token item replacement: old generation cannot seed current native progress",
            !startupClock.hasAdvanced(generation: 1) && !startupClock.hasAdvanced(generation: 2))
        startupClock.observe(generation: 2, playerSeconds: 0, transportRunning: true, positionSettled: true)
        startupClock.observe(generation: 2, playerSeconds: 180, transportRunning: true, positionSettled: false)
        startupClock.observe(generation: 2, playerSeconds: 180, transportRunning: true, positionSettled: true)
        check("direct audio/HLS: optimistic seek jump cannot count as native advancement",
            !startupClock.hasAdvanced(generation: 2))
        startupClock.observe(generation: 2, playerSeconds: 200, transportRunning: false, positionSettled: true)
        startupClock.observe(generation: 2, playerSeconds: 200, transportRunning: true, positionSettled: true)
        check("direct audio/HLS: paused gap cannot count as native advancement",
            !startupClock.hasAdvanced(generation: 2))
        startupClock.observe(generation: 2, playerSeconds: .nan, transportRunning: true, positionSettled: true)
        startupClock.observe(generation: 2, playerSeconds: 201, transportRunning: true, positionSettled: true)
        check("direct audio/HLS: invalid native sample clears the advancement baseline",
            !startupClock.hasAdvanced(generation: 2))
        startupClock.observe(generation: 2, playerSeconds: 201.25, transportRunning: true, positionSettled: true)
        check("direct audio/HLS: actual progress after seek/pause still starts",
            startupClock.hasAdvanced(generation: 2))
        startupClock.reset(generation: nil)
        startupClock.observe(generation: 2, playerSeconds: 202, transportRunning: true, positionSettled: true)
        check("teardown: delayed native progress cannot revive the retired item",
            !startupClock.hasAdvanced(generation: 2))

        // Exercise the current engine's synchronous seek-supersession wiring: no periodic tick is
        // delivered while this seek is pending. Its first completed position is a jump, not playback.
        let startupEngineSource = (try? String(contentsOfFile: "app/Sources/Player/AVPlayerEngine.swift", encoding: .utf8)) ?? ""
        check("picture and start evidence both respect the protected output signal",
              startupEngineSource.contains("outputObscured: player.isOutputObscuredDueToInsufficientExternalProtection")
              && startupEngineSource.contains("private func hasProducedPicture(atClock seconds: Double) -> Bool {\n        guard !player.isOutputObscuredDueToInsufficientExternalProtection else { return false }"))
        startupClock.reset(generation: 3)
        startupClock.observe(generation: 3, playerSeconds: 0, transportRunning: true, positionSettled: true)
        if let start = startupEngineSource.range(of: "private func supersedeSeekRequest()"),
           let end = startupEngineSource.range(of: "seekDestination.clear()", range: start.upperBound..<startupEngineSource.endIndex),
           startupEngineSource[start.upperBound..<end.lowerBound].contains("nativeStartupClock.reset(generation: itemGeneration)") {
            startupClock.reset(generation: 3)
        }
        startupClock.observe(generation: 3, playerSeconds: 120, transportRunning: true, positionSettled: true)
        check("seek between observer ticks: current seek supersession cannot turn a landing jump into playback",
            !startupClock.hasAdvanced(generation: 3))
        startupClock.observe(generation: 3, playerSeconds: 120.25, transportRunning: true, positionSettled: true)
        check("seek between observer ticks: subsequent native progress is accepted",
            startupClock.hasAdvanced(generation: 3))

        startupClock.beginSeek(generation: 3, requestID: 40)
        startupClock.finishSeek(generation: 3, requestID: 40)
        startupClock.observe(generation: 3, playerSeconds: 300, transportRunning: true, positionSettled: true)
        check("pre-start seek: synchronous issue/completion cannot count its first landing as advancement",
            !startupClock.hasAdvanced(generation: 3))
        startupClock.beginSeek(generation: 3, requestID: 41)
        startupClock.beginSeek(generation: 3, requestID: 42)
        startupClock.finishSeek(generation: 3, requestID: 41)
        startupClock.observe(generation: 3, playerSeconds: 400, transportRunning: true, positionSettled: true)
        startupClock.observe(generation: 3, playerSeconds: 400.25, transportRunning: true, positionSettled: true)
        check("same-item/token seek replacement: stale completion cannot clear the newer pending seek",
            startupClock.isSeekPending(generation: 3) && !startupClock.hasAdvanced(generation: 3))
        startupClock.reset(generation: 4)
        startupClock.beginSeek(generation: 4, requestID: 43)
        startupClock.finishSeek(generation: 3, requestID: 43)
        check("same-URL/token item replacement: stale completion with matching request cannot clear new item",
            startupClock.isSeekPending(generation: 4))
        startupClock.finishSeek(generation: 4, requestID: 43)
        startupClock.observe(generation: 4, playerSeconds: 500, transportRunning: true, positionSettled: true)
        startupClock.observe(generation: 4, playerSeconds: 500.25, transportRunning: true, positionSettled: true)
        check("pre-start seek: exact completion restores subsequent native-clock advancement",
            !startupClock.isSeekPending(generation: 4) && startupClock.hasAdvanced(generation: 4))
        check(
            "load timeout: an active AVPlayer remux defers to its progress-aware watchdog",
            StartPolicy.genericLoadTimeoutDefersToRemuxWatchdog(
                avPlayerActive: true,
                remuxPendingOrMounted: true)
        )
        check(
            "load timeout: direct AVPlayer still uses the generic timeout",
            !StartPolicy.genericLoadTimeoutDefersToRemuxWatchdog(
                avPlayerActive: true,
                remuxPendingOrMounted: false)
        )
        check(
            "load timeout: libmpv never defers to the AVPlayer remux watchdog",
            !StartPolicy.genericLoadTimeoutDefersToRemuxWatchdog(
                avPlayerActive: false,
                remuxPendingOrMounted: true)
        )

        check(
            "load timeout: the exact episode, source, retry and token owner may fire",
            StartPolicy.loadTimeoutOwnerIsCurrent(
                capturedEpisodeGeneration: 3,
                currentEpisodeGeneration: 3,
                capturedSourceGeneration: 4,
                currentSourceGeneration: 4,
                capturedResumeGeneration: 5,
                currentResumeGeneration: 5,
                capturedLoadToken: 6,
                currentLoadToken: 6)
        )
        check(
            "load timeout: a new source generation retires the old timer",
            !StartPolicy.loadTimeoutOwnerIsCurrent(
                capturedEpisodeGeneration: 3,
                currentEpisodeGeneration: 3,
                capturedSourceGeneration: 4,
                currentSourceGeneration: 5,
                capturedResumeGeneration: 5,
                currentResumeGeneration: 5,
                capturedLoadToken: 6,
                currentLoadToken: 6)
        )
        check(
            "load timeout: a new logical load token retires the old timer",
            !StartPolicy.loadTimeoutOwnerIsCurrent(
                capturedEpisodeGeneration: 3,
                currentEpisodeGeneration: 3,
                capturedSourceGeneration: 4,
                currentSourceGeneration: 4,
                capturedResumeGeneration: 5,
                currentResumeGeneration: 5,
                capturedLoadToken: 6,
                currentLoadToken: 7)
        )
        check(
            "load timeout: a pre-mount timer adopts the first token only while every generation remains exact",
            StartPolicy.loadTimeoutOwnerIsCurrent(
                capturedEpisodeGeneration: 3,
                currentEpisodeGeneration: 3,
                capturedSourceGeneration: 4,
                currentSourceGeneration: 4,
                capturedResumeGeneration: 5,
                currentResumeGeneration: 5,
                capturedLoadToken: Optional<Int>.none,
                currentLoadToken: 7)
        )

        let engineSource = (try? String(contentsOfFile: "app/Sources/Player/AVPlayerEngine.swift", encoding: .utf8)) ?? ""
        check("native DV: metadata has an independent bounded task", engineSource.contains("nativePreAttachDeadlineTask = Task")
            && engineSource.contains("nativePreflightTimeoutSeconds"))
        check("native DV: actual item attachment publishes the decode boundary", engineSource.contains("nativePreflightState.didAttach(")
            && engineSource.contains("uptime: ProcessInfo.processInfo.systemUptime"))
        check("AV startup: known DV/remux requires picture while unknown direct audio keeps clock proof",
            engineSource.contains("requiresVideoFrame: contentIsDolbyVision || isRemuxMounted")
                && engineSource.contains("renderedVideoFrame: hasProducedPlayableVideoFrame")
                && engineSource.contains("nativeStartupClock.hasAdvanced(generation: itemGeneration)"))
        check("AV startup: queued settled events require released recovery pin and live native settlement",
            engineSource.contains("positionSettled: recoveryPinnedSourceSeconds == nil && !seekEndBoundary.isPending")
                && engineSource.contains("!nativeStartupClock.isSeekPending(generation: itemGeneration)"))
        check("AV startup: exact observed generation owns native-clock progress",
            engineSource.contains("let observedGeneration = itemGeneration")
                && engineSource.contains("nativeStartupClock.reset(generation: observedGeneration)")
                && engineSource.contains("generation: observedGeneration, playerSeconds: time.seconds")
                && engineSource.contains("self.owns(item, loadToken: loadToken) else { return }")
                && engineSource.contains("nativeStartupClock.reset(generation: nil)"))
        check("AV seek: optimistic and completed positions have distinct settlement",
            engineSource.contains("publishSeekPosition(playerSeconds: clamped, positionSettled: false)")
                && engineSource.contains("publishSeekPosition(playerSeconds: landing, positionSettled: true)")
                && engineSource.contains("let positionSettled = pinnedPosition == nil && !self.seekEndBoundary.isPending"))
        check("AV seek: completion and queued position delivery retain exact item and seek ownership",
            engineSource.contains("self.itemGeneration == seekGeneration")
                && engineSource.contains("self.item === seekItem")
                && engineSource.contains("self.activeLoadToken == seekLoadToken")
                && engineSource.contains("loadToken: loadToken, seekRequestID: seekRequestGeneration")
                && engineSource.contains("loadToken: loadToken, seekRequestID: self.seekRequestGeneration")
                && engineSource.contains("capturedItemGeneration == self.itemGeneration")
                && engineSource.contains("seekRequestID == nil || seekRequestID == self.seekRequestGeneration"))
        check("AV pre-start: both direct and preroll seeks retain pending startup proof and exact completion",
            engineSource.contains("seekBeforeStart(playerSeconds: playerSeconds, item: item, loadToken: loadToken)")
                && engineSource.contains("seekBeforeStart(playerSeconds: target, item: item, loadToken: loadToken)")
                && engineSource.contains("nativeStartupClock.beginSeek(generation: generation, requestID: requestID)")
                && engineSource.contains("self.itemGeneration == generation,")
                && engineSource.contains("self.seekRequestGeneration == requestID,")
                && engineSource.contains("self.nativeStartupClock.finishSeek(generation: generation, requestID: requestID)")
                && engineSource.contains("!self.nativeStartupClock.isSeekPending(generation: observedGeneration)"))

        for (label, path) in [
            ("iOS/macOS", "app/Sources/PlayerScreen.swift"),
            ("tvOS", "app/SourcesTV/TVPlayerView.swift")
        ] {
            let source = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            check("\(label): first frame at zero is shared", source.contains("ApplePlaybackStartPolicy.hasStarted(")
                && source.contains("playbackStartEvidence"))
            check("\(label): startup, incoming-episode commit and same-load watchdog transfer require settled engine proof",
                source.components(separatedBy: "positionSettled: event.transportSettled").count == 4
                    && source.components(separatedBy: "avPlayerEvidence: avStartEvidence").count == 4
                    && source.contains("avStallWatchdogItemGeneration != av.currentItemGeneration,")
                    && source.contains("callbackBelongsToCommittedMedia(event.loadToken),")
                    && source.components(separatedBy: "rearmAVStallWatchdogItemGenerationIfOwned(by: event.loadToken)").count == 3)
            check("\(label): load timers defer to the remux owner", source.contains("ApplePlaybackStartPolicy.genericLoadTimeoutDefersToRemuxWatchdog("))
            if let start = source.range(of: "private func startAVStartWatchdog()") {
                let watchdog = String(source[start.lowerBound...])
                check("\(label): current source owns HLS exemption", watchdog.contains("PlayerEngineRouter.isHLS(curURL ?? url)"))
                check("\(label): startup phase polls current remux intent", watchdog.contains("AppleAVStartWatchdogPolicy.awaitingMountDecision(")
                    && watchdog.contains("remuxStartupSignal") && watchdog.contains("while true"))
                check("\(label): startup distinguishes native preflight from decoding", watchdog.contains("nativeStartupPhase")
                    && watchdog.contains("nativeDecodeClock.elapsed("))
                check("\(label): watchdog fences all three generations and token", watchdog.contains("ApplePlaybackStartPolicy.loadTimeoutOwnerIsCurrent(")
                    && watchdog.contains("capturedEpisodeGeneration") && watchdog.contains("capturedSourceGeneration")
                    && watchdog.contains("capturedResumeGeneration") && watchdog.contains("watchedLoadToken"))
            } else {
                check("\(label): startup watchdog is readable", false)
            }
        }

        print(failures == 0 ? "\nALL PASS" : "\n\(failures) FAILURE(S)")
        exit(failures == 0 ? 0 : 1)
    }
}

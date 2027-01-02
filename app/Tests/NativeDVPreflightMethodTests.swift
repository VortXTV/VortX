// Compiles exact AVPlayerEngine methods, replacing only AV objects with inert main-actor doubles.
// AVAsset intentionally ignores cancellation. No AVFoundation, URL, player session, media or network is used.
import Foundation

typealias PlayerLoadToken = Int
@MainActor final class AVDisplayCriteria {}
@MainActor final class AVPlayerItemVideoOutput {}
@MainActor final class AVPlayerItem {
    enum Status { case unknown, ready }
    var status: Status = .unknown
}
@MainActor final class AVAsset {
    enum Key { case preferredDisplayCriteria }
    var completion: CheckedContinuation<AVDisplayCriteria?, any Error>?
    func load(_ key: Key) async throws -> AVDisplayCriteria? {
        try await withCheckedThrowingContinuation { completion = $0 }
    }
    func finish(_ criteria: AVDisplayCriteria?) {
        completion?.resume(returning: criteria)
        completion = nil
    }
}
@MainActor enum DiagnosticsLog {
    static var messages: [String] = []
    static func log(_ tag: String, _ message: String) { messages.append(message) }
}
@MainActor enum HDRDisplayMode {
    static var applied: [AVDisplayCriteria] = []
    static var nativeDisplaySwitchSettled = true
    static var acceptsCriteria = true
    static func applyNativePreferredCriteria(_ criteria: AVDisplayCriteria, in window: Int?) -> Bool {
        applied.append(criteria)
        return acceptsCriteria
    }
}
@MainActor final class FixturePlayer {
    var currentItem: AVPlayerItem?
    var replacements = 0
    var allowsExternalPlayback = true
    var externalOnReplace: [Bool] = []
    func replaceCurrentItem(with item: AVPlayerItem?) {
        externalOnReplace.append(allowsExternalPlayback)
        currentItem = item
        replacements += 1
    }
}
@MainActor final class PreflightFixtureEngine {
    // Same stored counter/default as the actual AV owner; the runner retains its real retirement method.
    var subtitleAlignmentGeneration: UInt64 = 0
    var nativeMediaAdmission: (@Sendable () -> Bool)?
    var activeLoadToken: PlayerLoadToken? = 1
    var itemGeneration: UInt64 = 1
    var nativePreflightState = AppleAVStartWatchdogPolicy.NativePreflightState()
    let displayHold = TVDisplayPlaybackHold()
    var nativePreAttachTask: Task<Void, Never>?
    var nativePreAttachDeadlineTask: Task<Void, Never>?
    var replacementReadyDeadlineTask: Task<Void, Never>?
    final class BufferedInput {
        var retirements = 0
        func retire() { retirements += 1 }
    }
    var nextVideoRemuxInput: BufferedInput?
    var mountedNextVideo: BufferedInput?
    var publicVideo = true
    func permitsAirPlayVideo(for item: AVPlayerItem) -> Bool { publicVideo }
    var coldLocalRemuxPreparation: Int?
    var remuxHLSServer: Int?
    var isRemuxMounted: Bool { remuxHLSServer != nil }
    var coldRemuxCancellations = 0
    func cancelColdLocalRemuxPreparation() {
        coldLocalRemuxPreparation = nil
        coldRemuxCancellations += 1
    }
    var nativeDisplayCriteria: AVDisplayCriteria?
    var fatalErrorEmitted = false
    var terminalLatch = Terminal()
    struct Terminal { var hasEmitted = false }
    var item: AVPlayerItem?
    var videoOutput: AVPlayerItemVideoOutput?
    let player = FixturePlayer()
    var playbackRequested = true
    var readyPlayCalls = 0
    func observe(_ item: AVPlayerItem, loadToken: PlayerLoadToken) {}
    func handleStatus(_ item: AVPlayerItem, loadToken: PlayerLoadToken) {
        if playbackRequested { readyPlayCalls += 1 }
    }
}

@main @MainActor private enum NativeDVPreflightMethodTests {
    static var failures = 0
    static func check(_ name: String, _ ok: Bool) {
        print("\(ok ? "PASS" : "FAIL")  \(name)")
        if !ok { failures += 1 }
    }
    static func flush() async { for _ in 0..<20 { await Task.yield() } }
    static func start(_ engine: PreflightFixtureEngine, _ asset: AVAsset, _ item: AVPlayerItem) {
        engine.beginNativeDVPreAttach(
            asset: asset, item: item, output: AVPlayerItemVideoOutput(),
            loadToken: engine.activeLoadToken!, generation: engine.itemGeneration)
    }
    static func main() async {
        typealias Policy = AppleAVStartWatchdogPolicy
        let slow = PreflightFixtureEngine(), slowAsset = AVAsset(), slowItem = AVPlayerItem()
        slow.playbackRequested = false
        slowItem.status = .ready
        let armedAt = ProcessInfo.processInfo.systemUptime
        var clock = Policy.NativeDecodeClock(uptime: armedAt, activeTime: armedAt)
        start(slow, slowAsset, slowItem)
        await flush()
        check("actual begin publishes owned preparation", slow.phase == .preparing(generation: 1))
        check("actual begin leaves item unattached while metadata pending", slow.player.currentItem == nil)

        let loaded = PreflightFixtureEngine(), loadedAsset = AVAsset(), loadedItem = AVPlayerItem()
        let criteria = AVDisplayCriteria()
        start(loaded, loadedAsset, loadedItem)
        await flush()
        loadedAsset.finish(criteria)
        await flush()
        check("loaded metadata attaches exact item", loaded.player.currentItem === loadedItem)
        check("loaded metadata applies exact Apple-owned criteria", loaded.nativeDisplayCriteria === criteria
            && HDRDisplayMode.applied.last === criteria)
        check("successful attach cancels both pending tasks", loaded.nativePreAttachTask == nil
            && loaded.nativePreAttachDeadlineTask == nil)
        if case .attached(let owner, let time) = loaded.phase {
            check("actual attach publishes exact generation and uptime", owner == 1 && time >= armedAt)
        } else { check("actual attach publishes exact generation and uptime", false) }

        let revoked = PreflightFixtureEngine(), queued = AVAsset()
        revoked.nativeMediaAdmission = { true }
        start(revoked, queued, AVPlayerItem())
        await flush()
        revoked.nativeMediaAdmission = { false }
        queued.finish(AVDisplayCriteria())
        await flush()
        check("retired media cannot publish delayed criteria or attach", revoked.player.currentItem == nil
            && revoked.nativeDisplayCriteria == nil && HDRDisplayMode.applied.count == 1)
        revoked.invalidateLoadToken()

        let replaced = PreflightFixtureEngine(), retiredAsset = AVAsset(), retiredItem = AVPlayerItem()
        start(replaced, retiredAsset, retiredItem)
        await flush()
        // The real load path first invalidates the old token, then installs the new generation/token.
        replaced.invalidateLoadToken()
        replaced.itemGeneration = 2
        replaced.activeLoadToken = 2
        let replacementAsset = AVAsset(), replacementItem = AVPlayerItem()
        start(replaced, replacementAsset, replacementItem)
        await flush()
        retiredAsset.finish(AVDisplayCriteria())
        await flush()
        check("ignored cancellation cannot attach superseded generation", replaced.player.currentItem == nil)
        check("stale criteria cannot reconfigure display", HDRDisplayMode.applied.count == 1)
        replacementAsset.finish(nil)
        await flush()
        check("new generation fail-soft attachment succeeds", replaced.player.currentItem === replacementItem)

        let stopped = PreflightFixtureEngine(), stoppedAsset = AVAsset(), stoppedItem = AVPlayerItem()
        start(stopped, stoppedAsset, stoppedItem)
        await flush()
        let replacementDeadline = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        stopped.replacementReadyDeadlineTask = replacementDeadline
        stopped.invalidateLoadToken() // Same production cancellation used first by stop().
        check("stop invalidation cancels replacement deadline and cold remux ownership",
              replacementDeadline.isCancelled && stopped.replacementReadyDeadlineTask == nil
                && stopped.coldRemuxCancellations == 1)
        stoppedAsset.finish(AVDisplayCriteria())
        await flush()
        check("stop invalidation prevents late attach and criteria", stopped.player.currentItem == nil
            && HDRDisplayMode.applied.count == 1 && stopped.phase == .retired)

        let failed = PreflightFixtureEngine(), failedAsset = AVAsset(), failedItem = AVPlayerItem()
        start(failed, failedAsset, failedItem)
        await flush()
        failed.terminalLatch.hasEmitted = true
        failedAsset.finish(AVDisplayCriteria())
        await flush()
        check("terminal receipt prevents late attach and criteria", failed.player.currentItem == nil
            && HDRDisplayMode.applied.count == 1 && failed.phase == .retired)
        failed.invalidateLoadToken()

        // Exercise the same deadline while the display manager never reports a switch end.
        HDRDisplayMode.nativeDisplaySwitchSettled = false
        let wedged = PreflightFixtureEngine(), wedgedAsset = AVAsset(), wedgedItem = AVPlayerItem()
        start(wedged, wedgedAsset, wedgedItem)
        await flush()
        wedgedAsset.finish(criteria)
        await flush()
        check("a pending HDMI negotiation keeps the independent deadline armed",
              wedged.player.currentItem == nil && wedged.nativePreAttachDeadlineTask != nil)
        let preDeadlineApplyCount = HDRDisplayMode.applied.count

        // The real ten-second independent production timer must fire despite AVAsset ignoring cancellation.
        try? await Task.sleep(for: .seconds(10.25))
        await flush()
        check("a missing display signal cannot block native playback indefinitely",
              wedged.player.currentItem === wedgedItem && wedged.player.replacements == 1
                && wedged.nativePreAttachTask == nil && wedged.nativePreAttachDeadlineTask == nil
                && DiagnosticsLog.messages.contains { $0.contains("reason=display-deadline") })
        HDRDisplayMode.nativeDisplaySwitchSettled = true
        try? await Task.sleep(for: .milliseconds(75))
        check("a late switch end cannot issue another attach", wedged.player.replacements == 1)
        let attachedSample = ProcessInfo.processInfo.systemUptime
        let elapsed = clock.elapsed(phase: slow.phase, uptime: attachedSample, activeTime: attachedSample)
        check("uncooperative metadata is bounded by independent deadline", slow.player.currentItem === slowItem)
        check("deadline never guesses criteria or changes paused intent", slow.nativeDisplayCriteria == nil
            && !slow.playbackRequested && slow.readyPlayCalls == 0)
        check("deadline reports criteria unavailable explicitly", DiagnosticsLog.messages.contains {
            $0.contains("metadata-deadline-criteria-unavailable")
        })
        check("logged 10.25s scenario retains real decode opportunity", Policy.awaitingMountDecision(
            elapsed: attachedSample - armedAt, ownerCurrent: true, remuxMounted: false, remuxExpected: false,
            directTimeout: 10, remuxAttachTimeout: 30, nativePhase: slow.phase,
            nativeDecodeElapsed: elapsed) == .keepWaiting)
        let replacementsBeforeLate = slow.player.replacements
        slowAsset.finish(AVDisplayCriteria())
        await flush()
        check("late ignored-cancel completion cannot attach again", slow.player.replacements == replacementsBeforeLate)
        check("late ignored-cancel completion cannot change criteria", slow.nativeDisplayCriteria == nil
            && HDRDisplayMode.applied.count == preDeadlineApplyCount)

        let waiting = PreflightFixtureEngine()
        waiting.nextVideoRemuxInput = PreflightFixtureEngine.BufferedInput()
        waiting.invalidateLoadToken()
        check("a queued input cannot cross invalidation before preparation starts", waiting.nextVideoRemuxInput == nil)

        let movie = PreflightFixtureEngine()
        movie.mountedNextVideo = PreflightFixtureEngine.BufferedInput()
        movie.attachPreparedItem(AVPlayerItem(), output: AVPlayerItemVideoOutput(), loadToken: 1, generation: 1)
        check("AirPlay cannot receive the local video address", !movie.player.allowsExternalPlayback)
        movie.mountedNextVideo = nil
        movie.attachPreparedItem(AVPlayerItem(), output: AVPlayerItemVideoOutput(), loadToken: 1, generation: 1)
        check("AirPlay is restored only after replacing the local item",
              movie.player.externalOnReplace == [false, false] && movie.player.allowsExternalPlayback)

        movie.publicVideo = false
        movie.attachPreparedItem(AVPlayerItem(), output: AVPlayerItemVideoOutput(), loadToken: 1, generation: 1)
        check("a private replacement closes external delivery before it attaches",
              movie.player.externalOnReplace.last == false && !movie.player.allowsExternalPlayback)
        movie.publicVideo = true
        movie.remuxHLSServer = 1
        movie.attachPreparedItem(AVPlayerItem(), output: AVPlayerItemVideoOutput(), loadToken: 1, generation: 1)
        check("a remux stays local even if the upstream movie is public",
              movie.player.externalOnReplace.last == false && !movie.player.allowsExternalPlayback)
        movie.remuxHLSServer = nil
        movie.attachPreparedItem(AVPlayerItem(), output: AVPlayerItemVideoOutput(), loadToken: 2, generation: 1)
        check("an old load cannot reopen a private route", !movie.player.allowsExternalPlayback)
        movie.attachPreparedItem(AVPlayerItem(), output: AVPlayerItemVideoOutput(), loadToken: 1, generation: 1)
        check("the next eligible movie restores AirPlay only after replacing the remux",
              movie.player.externalOnReplace.last == false && movie.player.allowsExternalPlayback)

        let opening = PreflightFixtureEngine(), reading = PreflightFixtureEngine()
        let preparing = PreflightFixtureEngine.BufferedInput(), active = PreflightFixtureEngine.BufferedInput()
        opening.nextVideoRemuxInput = PreflightFixtureEngine.BufferedInput()
        opening.mountedNextVideo = preparing
        opening.coldLocalRemuxPreparation = 1
        opening.invalidateLoadToken()
        opening.invalidateLoadToken()
        check("a cancelled remux discards pending input and retires its reader once",
              opening.nextVideoRemuxInput == nil && opening.mountedNextVideo == nil && preparing.retirements == 1)

        reading.mountedNextVideo = active
        reading.coldLocalRemuxPreparation = 1
        reading.remuxHLSServer = 1
        reading.invalidateLoadToken()
        check("an attached remux keeps its reader until the server is stopped",
              reading.mountedNextVideo === active && active.retirements == 0)

        reading.invalidateLoadToken()
        check("the running server still owns its reader after preparation completes",
              reading.coldLocalRemuxPreparation == nil && reading.mountedNextVideo === active && active.retirements == 0)

        // A native DV MP4 can be ready while the HDMI output is still negotiating. Neither
        // the decoder nor its clock may start under the previous display mode.
        HDRDisplayMode.nativeDisplaySwitchSettled = false
        let switching = PreflightFixtureEngine(), switchingAsset = AVAsset(), switchingItem = AVPlayerItem()
        switching.playbackRequested = false
        switchingItem.status = .ready
        start(switching, switchingAsset, switchingItem)
        await flush()
        switchingAsset.finish(criteria)
        await flush()
        check("accepted native DV criteria hold attachment during HDMI negotiation",
              switching.nativeDisplayCriteria === criteria && switching.player.currentItem == nil
                && switching.phase == .preparing(generation: 1))
        // Await this generation's actual poller. A slow runner may not schedule a
        // 25 ms poll within a fixed sleep, and a deadline fallback must not pass.
        let settling = switching.nativePreAttachTask
        let logStart = DiagnosticsLog.messages.count
        HDRDisplayMode.nativeDisplaySwitchSettled = true
        await settling?.value
        let settled = DiagnosticsLog.messages.dropFirst(logStart).contains {
            $0.contains("native display preflight completed reason=display-settled")
        }
        check("settled native DV attaches once with the original pause intent",
              settled && switching.player.currentItem === switchingItem && switching.player.replacements == 1
                && switching.readyPlayCalls == 0 && switching.nativePreAttachTask == nil
                && switching.nativePreAttachDeadlineTask == nil)

        HDRDisplayMode.nativeDisplaySwitchSettled = false
        let abandoned = PreflightFixtureEngine(), abandonedAsset = AVAsset()
        start(abandoned, abandonedAsset, AVPlayerItem())
        await flush()
        abandonedAsset.finish(criteria)
        await flush()
        let retiring = abandoned.nativePreAttachTask
        abandoned.invalidateLoadToken()
        abandoned.activeLoadToken = 1
        abandoned.itemGeneration += 1
        HDRDisplayMode.nativeDisplaySwitchSettled = true
        await retiring?.value
        check("a superseded same-token generation cannot attach on a later switch end",
              retiring?.isCancelled == true && abandoned.player.replacements == 0)

        HDRDisplayMode.nativeDisplaySwitchSettled = false
        HDRDisplayMode.acceptsCriteria = false
        let refused = PreflightFixtureEngine(), refusedAsset = AVAsset(), refusedItem = AVPlayerItem()
        start(refused, refusedAsset, refusedItem)
        await flush()
        refusedAsset.finish(criteria)
        await flush()
        check("refused criteria do not wait for an unrelated display switch", refused.player.currentItem === refusedItem)
        HDRDisplayMode.acceptsCriteria = true
        HDRDisplayMode.nativeDisplaySwitchSettled = true

        for engine in [slow, loaded, replaced, stopped, failed, switching, abandoned, refused, wedged] { engine.invalidateLoadToken() }
        print(failures == 0 ? "ALL PASS" : "\(failures) FAILURE(S)")
        exit(failures == 0 ? 0 : 1)
    }
}

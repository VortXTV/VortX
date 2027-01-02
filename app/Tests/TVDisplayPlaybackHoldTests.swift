import Foundation

@main
struct TVDisplayPlaybackHoldTests {
    @MainActor private final class Display { var settled = false }

    @MainActor static func main() async {
        #if DISPLAY_FIXTURE
        await testRendererAdapters()
        await testThirdPartyDisplaySwitch()
        #endif
        // Bedroom, 15:09:04.13. A video frame was ready at 42 ms but HDMI
        // was black through +3.014s and the display settled at +3.328s.
        for origin in [0.042, 732.042] {
            let gate = TVDisplayPlaybackHold()
            var elapsed = 0.0
            var position = origin
            var resumes: [Bool] = []
            let display = Display()
            gate.begin(paused: false, until: { display.settled }, release: { resumes.append($0) })
            while elapsed < 4.0 {
                elapsed += 0.02
                if elapsed >= 3.328 { display.settled = true }
                if elapsed > 0.15 && elapsed < 0.17 {
                    // Actual Start after the request must not overwrite intent or deadline.
                    gate.begin(paused: true, until: { false }, release: { _ in fatalError("double hold") })
                }
                if !gate.isHolding { position += 0.02 }
                gate.tick(elapsed: elapsed)
                if !display.settled { precondition(position == origin && resumes.isEmpty) }
            }
            precondition(resumes == [false] && abs(position - origin - 0.66) < 0.001)
        }
        let gate = TVDisplayPlaybackHold()
        var releases: [Bool] = []
        func begin(_ paused: Bool = false) {
            gate.begin(paused: paused, until: { false }, release: { releases.append($0) })
        }
        precondition(!gate.updateIntent(paused: true) && !gate.isHolding)
        begin()
        precondition(gate.updateIntent(paused: true))
        gate.tick(elapsed: 5.99)
        precondition(releases.isEmpty && gate.requestedPause == true)
        gate.tick(elapsed: 6)
        precondition(releases == [true] && !gate.isHolding)
        begin(true)
        precondition(gate.updateIntent(paused: false))
        gate.tick(elapsed: 6)
        precondition(releases == [true, false])
        // No Start arrives when the panel already matches. Follow the existing
        // one-second no-switch window instead of waiting the whole safety limit.
        let display = Display()
        gate.begin(paused: false, until: { display.settled }, release: { releases.append($0) })
        gate.tick(elapsed: 0.99)
        precondition(gate.isHolding)
        display.settled = true
        gate.tick(elapsed: 1)
        precondition(releases == [true, false, false])
        // Replacement in the same controller, including a reused logical token.
        gate.begin(paused: false, until: { true }, release: { _ in fatalError("retired release") })
        precondition(gate.invalidate() == false)
        begin(true)
        try! await Task.sleep(for: .milliseconds(95))
        precondition(gate.requestedPause == true && releases.count == 3)
        precondition(gate.invalidate() == true)
        gate.tick(elapsed: 10)
        precondition(releases.count == 3)
        gate.begin(paused: false, until: { true }, release: { releases.append($0) })
        for _ in 0..<100 where gate.isHolding { try! await Task.sleep(for: .milliseconds(10)) }
        precondition(!gate.isHolding && releases.count == 4)
        // Bedroom, 12:59:43. The hold ended 7.4 s in because its timers waited for a busy
        // background pool. Occupy every pool thread and require the release on time.
        let busy = DispatchSemaphore(value: 0)
        let workers = ProcessInfo.processInfo.activeProcessorCount * 2
        for _ in 0..<workers { Task.detached { occupy(busy) } }
        let started = ProcessInfo.processInfo.systemUptime
        gate.begin(paused: false, until: { true }, release: { _ in
            releases.append(false)
            for _ in 0..<workers { busy.signal() }
        })
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { for _ in 0..<workers { busy.signal() } }
        while gate.isHolding { await nextMainTurn() }
        precondition(ProcessInfo.processInfo.systemUptime - started < 1, "busy background work cannot extend the hold")
        precondition(releases.count == 5)
        print("PASS display hold, fresh and resumed opening, bounded fallback, user intent and retirement")
    }
}

private func occupy(_ semaphore: DispatchSemaphore) { semaphore.wait() }

@MainActor private func nextMainTurn() async {
    await withCheckedContinuation { turn in
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(10)) { turn.resume() }
    }
}

#if DISPLAY_FIXTURE
// The runner appends the current engine methods in this file's scope.
private enum MPVProperty { static let pause = "pause" }
import os
private enum DiagnosticsLog {
    static func log(_ tag: String, _ text: String) {}
    static func logSync(_ tag: String, _ text: String) {}
}
private extension Notification.Name {
    static let AVDisplayManagerModeSwitchStart = Notification.Name("Start")
    static let AVDisplayManagerModeSwitchEnd = Notification.Name("End")
}
@MainActor private final class DisplayManager {
    var isDisplayModeSwitchInProgress = false
}

@MainActor private func testThirdPartyDisplaySwitch() async {
    let aether = AetherEngineController()
    SwitchFixture.installModeSwitchObservers()
    let center = NotificationCenter.default
    precondition(SwitchFixture.criteriaManager == nil && SwitchFixture.nativeDisplaySwitchSettled)
    center.post(name: .AVDisplayManagerModeSwitchStart, object: nil)
    precondition(!SwitchFixture.nativeDisplaySwitchSettled, "Aether's first HDMI switch must close the gate")
    aether.holdForDisplaySwitch { SwitchFixture.nativeDisplaySwitchSettled }
    center.post(name: .AVDisplayManagerModeSwitchEnd, object: nil)
    precondition(!SwitchFixture.nativeDisplaySwitchSettled && aether.player?.timeControlStatus == .paused)
    // A second switch supersedes the first End's pending dwell.
    center.post(name: .AVDisplayManagerModeSwitchStart, object: nil)
    try! await Task.sleep(for: .milliseconds(410))
    precondition(!SwitchFixture.nativeDisplaySwitchSettled && aether.player?.timeControlStatus == .paused)
    center.post(name: .AVDisplayManagerModeSwitchEnd, object: nil)
    for _ in 0..<100 where aether.displayHold.isHolding { try! await Task.sleep(for: .milliseconds(20)) }
    precondition(SwitchFixture.nativeDisplaySwitchSettled && aether.player?.timeControlStatus == .playing)

    // No matching End. A retired Aether mount cannot strand the shared state
    // for the next HLS master or native preflight.
    center.post(name: .AVDisplayManagerModeSwitchStart, object: nil)
    precondition(!SwitchFixture.nativeDisplaySwitchSettled)
    for _ in 0..<160 where !SwitchFixture.isSwitchSettled { try! await Task.sleep(for: .milliseconds(50)) }
    precondition(SwitchFixture.nativeDisplaySwitchSettled)
    center.post(name: .AVDisplayManagerModeSwitchEnd, object: nil)
    precondition(SwitchFixture.nativeDisplaySwitchSettled, "a late End cannot reopen a settled hold")
    print("PASS first Aether HDMI Start without criteria, superseded dwell, lost and late End")
}

@MainActor private final class MPVMetalViewController {
    let displayHold = TVDisplayPlaybackHold()
    var activeLoadToken: Int? = 1
    var nativeMediaAdmission: (() -> Bool)?
    var mpv = OpaquePointer(bitPattern: 1)
    var configuredLiveMode = false, startMuted = false, keepsDisplayMode = false, restoreDisplayPlayOnLoad = false
    var hardwarePause = false, refusesWrites = false
    var events: [Bool] = []
    let MPV_FORMAT_FLAG = 1
    func getFlag(_ name: String, handle: OpaquePointer) -> Bool { hardwarePause }
    func mpv_set_property(_ handle: OpaquePointer, _ name: String, _ format: Int, _ value: inout Int32) -> Int32 {
        guard !refusesWrites else { return -1 }
        hardwarePause = value == 1
        return 0
    }
    func emit(_ name: String, _ flag: Bool, loadToken: Int?) { events.append(flag) }
    var viewerPause: Bool {
        get { getFlag(MPVProperty.pause) }
        set { setFlag(MPVProperty.pause, newValue) }
    }
}

@MainActor private final class Transport {
    enum Status { case paused, playing }
    var timeControlStatus = Status.playing
    var rate: Float = 1 { didSet { timeControlStatus = rate > 0 ? .playing : .paused } }
    func pause() { timeControlStatus = .paused }
    func play() { timeControlStatus = .playing }
}
@MainActor private final class AVPlayerEngineController {
    let player = Transport(), displayHold = TVDisplayPlaybackHold()
    var lastLoadLive = false, playbackRequested = true, fatalErrorEmitted = false, didStart = true
    var terminalLatch = (hasEmitted: false, other: false)
    var activeLoadToken: Int? = 1, itemGeneration = 1
    var nativeMediaAdmission: (() -> Bool)?
    var item: NSObject? = NSObject()
    func owns(_ item: NSObject, loadToken: Int) -> Bool { self.item === item && activeLoadToken == loadToken }
    // Only the real transport methods drive pause, resume and display intent.
    // Recovery and EOF cannot fire in these non-terminal test mounts.
    enum Terminal { case error(String) }
    enum EndDecision { case contentEOF, remuxFailure(String), recoverablePublishedTail }
    struct Deferred {
        let receipt: (loadToken: Int, generation: Int, mountIdentity: Int)
        let terminal: Terminal, reason: String, claimsPublishedTailRetry: Bool
    }
    struct NoRecovery {
        func end() {}
        func consume(generation: Int) -> Terminal? { nil }
    }
    let deferredTerminal = NoRecovery(), bufferedWait = NoRecovery()
    let requestedRate: Float = 1.25, playbackMountIdentity = 1
    static let pausedExpiryRecoveryReason = "expired"
    var pendingPlaybackIntent: Bool?
    var deferredEventOwnedRecovery: Deferred?
    func refreshPendingIntentTransport() {}
    func resetSurfaceStallEvidence() {}
    func logTransport(_ text: String) {}
    func emit(_ name: String, _ flag: Bool) {}
    func deliverTerminal(_ event: Terminal, loadToken: Int, generation: Int) { fatalError() }
    func eventReceiptStillOwnsCurrentItem(_ receipt: Any, item: NSObject) -> Bool { fatalError() }
    func currentRemuxItemEndDecision() -> EndDecision { fatalError() }
    func resumeFinalizedEvent(receipt: Any, eventItem: NSObject, terminal: Terminal,
                              claimsPublishedTailRetry: Bool) { fatalError() }
    func pausedExpiryAdmitsImmediateReplacement(_ item: NSObject) -> Bool { fatalError() }
    func retryFreshItemOnHealthyMount(reason: String, claimsPublishedTailRetry: Bool) -> Bool { fatalError() }
    func scheduleEventOwnedRecovery(receipt: Any, eventItem: NSObject, terminal: Terminal,
                                    reason: String, claimsPublishedTailRetry: Bool) -> Bool { fatalError() }
}
@MainActor private final class AetherEngineController {
    let displayHold = TVDisplayPlaybackHold()
    var player: Transport? = Transport()
    var mount: UInt64 = 1, terminalMount: UInt64?
    var lastPaused: Bool? = false
    var displayOnDemand = true, displayPlayDeferred = false, pendingDisplayPause: Bool?
    func refillIntent(paused: Bool) {}
    func retireRefill(clear: Bool) -> Bool { false }
    func ownsMount(_ generation: UInt64) -> Bool { mount == generation }
    func receiveBridgePause(_ paused: Bool) {
        if !interceptDisplayTransport(paused: paused, generation: mount) { emitPause(paused) }
    }
    func emitPause(_ state: Bool) { lastPaused = state }
}

@MainActor private func testRendererAdapters() async {
    let mpv = MPVMetalViewController()
    mpv.holdForDisplaySwitch { false }
    precondition(mpv.hardwarePause && !mpv.viewerPause && mpv.events.isEmpty)
    mpv.viewerPause = true
    mpv.holdForDisplaySwitch { true }
    mpv.displayHold.tick(elapsed: 6)
    precondition(mpv.hardwarePause && mpv.viewerPause && mpv.events == [true])
    mpv.holdForDisplaySwitch { true }
    mpv.viewerPause = false
    precondition(mpv.hardwarePause && !mpv.viewerPause)
    mpv.displayHold.tick(elapsed: 0.3)
    precondition(!mpv.hardwarePause)
    mpv.refusesWrites = true
    mpv.holdForDisplaySwitch { false }
    precondition(!mpv.displayHold.isHolding)
    mpv.refusesWrites = false
    mpv.configuredLiveMode = true
    mpv.holdForDisplaySwitch { false }
    precondition(!mpv.hardwarePause)
    mpv.configuredLiveMode = false
    mpv.startMuted = true
    mpv.holdForDisplaySwitch { false }
    precondition(!mpv.hardwarePause)
    mpv.startMuted = false
    // A trailer opened with its button plays with sound and never waits for the TV.
    mpv.keepsDisplayMode = true
    mpv.holdForDisplaySwitch { false }
    precondition(!mpv.hardwarePause && !mpv.displayHold.isHolding, "a trailer starts at once")
    mpv.keepsDisplayMode = false
    mpv.holdForDisplaySwitch { true }
    mpv.activeLoadToken = 2
    mpv.displayHold.tick(elapsed: 0.3)
    precondition(mpv.hardwarePause)

    let av = AVPlayerEngineController()
    av.holdForDisplaySwitch { true }
    precondition(av.player.timeControlStatus == .paused)
    av.displayHold.tick(elapsed: 1)
    precondition(av.player.timeControlStatus == .playing)
    av.holdForDisplaySwitch { true }
    av.pause()
    av.displayHold.tick(elapsed: 1)
    precondition(av.player.timeControlStatus == .paused)
    av.play()
    // PiP or an interruption can pause AVPlayer while the app's last
    // explicit command is still Play. A display change cannot undo that.
    av.player.pause()
    precondition(av.didStart && av.playbackRequested)
    av.holdForDisplaySwitch { true }
    av.displayHold.tick(elapsed: 1)
    precondition(av.player.timeControlStatus == .paused, "a system pause must survive display matching")
    av.holdForDisplaySwitch { true }
    precondition(av.displayHold.isHolding, "mounted paused AVPlayer must also accept a switch")
    av.play()
    av.holdForDisplaySwitch { false }
    precondition(av.player.timeControlStatus == .paused)
    av.displayHold.tick(elapsed: 1)
    precondition(av.player.timeControlStatus == .playing && av.player.rate == av.requestedRate)
    av.player.pause()
    av.holdForDisplaySwitch { true }
    av.togglePause()
    precondition(av.displayHold.requestedPause == false)
    av.pause()
    av.displayHold.tick(elapsed: 1)
    precondition(av.player.timeControlStatus == .paused)
    av.play()
    av.player.pause()
    av.didStart = false
    av.holdForDisplaySwitch { true }
    av.displayHold.tick(elapsed: 1)
    precondition(av.player.timeControlStatus == .paused, "only ready may start an unready mount")
    av.holdForDisplaySwitch { true }
    av.didStart = true
    av.displayHold.tick(elapsed: 1)
    precondition(av.player.timeControlStatus == .playing, "ready while black must play after settlement")
    av.holdForDisplaySwitch { true }
    av.itemGeneration += 1
    av.displayHold.tick(elapsed: 1)
    precondition(av.player.timeControlStatus == .paused)

    let pending = AetherEngineController()
    pending.lastPaused = true
    pending.player?.pause()
    pending.play() // bridge has not yet acknowledged .playing
    // Keep the display unsettled until the asynchronous bridge pause arrives.
    // Otherwise the real 30 ms poll can release the hold between observations.
    let screen = DisplayManager()
    screen.isDisplayModeSwitchInProgress = true
    pending.holdForDisplaySwitch { !screen.isDisplayModeSwitchInProgress }
    precondition(pending.displayHold.requestedPause == false, "pending Play must beat the previous paused receipt")
    pending.receiveBridgePause(false)
    for _ in 0..<100 where pending.player?.timeControlStatus == .playing { try! await Task.sleep(for: .milliseconds(5)) }
    precondition(pending.player?.timeControlStatus == .paused)
    screen.isDisplayModeSwitchInProgress = false
    pending.displayHold.tick(elapsed: 1)
    precondition(pending.player?.timeControlStatus == .playing)
    pending.receiveBridgePause(false) // explicit command is now acknowledged
    precondition(pending.pendingDisplayPause == nil)
    pending.player?.pause()
    pending.receiveBridgePause(true) // independent system interruption
    pending.holdForDisplaySwitch { true }
    pending.displayHold.tick(elapsed: 1)
    precondition(pending.player?.timeControlStatus == .paused)

    let aether = AetherEngineController()
    aether.holdForDisplaySwitch { true }
    aether.togglePause()
    aether.displayHold.tick(elapsed: 1)
    precondition(aether.player?.timeControlStatus == .paused)
    aether.holdForDisplaySwitch { true }
    aether.togglePause()
    precondition(aether.player?.timeControlStatus == .paused)
    aether.displayHold.tick(elapsed: 1)
    precondition(aether.player?.timeControlStatus == .playing)
    aether.holdForDisplaySwitch { true }
    aether.mount += 1
    aether.displayHold.tick(elapsed: 1)
    precondition(aether.player?.timeControlStatus == .paused)
    print("PASS mpv, AVPlayer and Aether display handoffs and retired owners")
}
#endif

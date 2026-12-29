import Foundation

@main
struct TVDisplayPlaybackHoldTests {
    @MainActor private final class Display { var settled = false }

    @MainActor static func main() async {
        #if DISPLAY_FIXTURE
        testRendererAdapters()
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
        print("PASS display hold, fresh and resumed opening, bounded fallback, user intent and retirement")
    }
}

#if DISPLAY_FIXTURE
// The runner appends the current engine methods in this file's scope.
private enum MPVProperty { static let pause = "pause" }
private enum DiagnosticsLog { static func log(_ tag: String, _ text: String) {} }
@MainActor private final class MPVMetalViewController {
    let displayHold = TVDisplayPlaybackHold()
    var activeLoadToken: Int? = 1
    var nativeMediaAdmission: (() -> Bool)?
    var mpv = OpaquePointer(bitPattern: 1)
    var configuredLiveMode = false, startMuted = false, restoreDisplayPlayOnLoad = false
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
    func pause() { timeControlStatus = .paused }
    func play() { timeControlStatus = .playing }
}
@MainActor private final class AVPlayerEngineController {
    let player = Transport(), displayHold = TVDisplayPlaybackHold()
    var lastLoadLive = false, playbackRequested = true, fatalErrorEmitted = false
    var terminalLatch = (hasEmitted: false, other: false)
    var activeLoadToken: Int? = 1, itemGeneration = 1
    var nativeMediaAdmission: (() -> Bool)?
    var item: NSObject? = NSObject()
    func owns(_ item: NSObject, loadToken: Int) -> Bool { self.item === item && activeLoadToken == loadToken }
    func play() { player.play() }
}
@MainActor private final class AetherEngineController {
    let displayHold = TVDisplayPlaybackHold()
    var player: Transport? = Transport()
    var mount = 1, terminalMount: Int?
    var lastPaused: Bool? = false
    var displayOnDemand = true, displayPlayDeferred = false, displayPauseIntent = false
    func ownsMount(_ generation: Int) -> Bool { mount == generation }
    func emitPause(_ state: Bool) { lastPaused = state }
}

@MainActor private func testRendererAdapters() {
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
    av.playbackRequested = false
    av.displayHold.tick(elapsed: 1)
    precondition(av.player.timeControlStatus == .paused)
    av.playbackRequested = true
    av.play()
    av.holdForDisplaySwitch { true }
    av.itemGeneration += 1
    av.displayHold.tick(elapsed: 1)
    precondition(av.player.timeControlStatus == .paused)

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

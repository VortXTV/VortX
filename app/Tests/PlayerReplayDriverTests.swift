import AVFoundation

@MainActor protocol PlayerEngine: AnyObject {
    var primarySubtitleID: Int { get }
    var subtitleAlignmentRevision: UInt64? { get }
    func setSubtitleTrack(_ id: Int)
}

@MainActor class TestDriver: PlayerEngine {
    var primarySubtitleID = -1
    var subtitleAlignmentRevision: UInt64? = 0
    func setSubtitleTrack(_ id: Int) { primarySubtitleID = id }
}

@MainActor final class MPVMetalViewController: TestDriver {
    var replayStepReady = false
    var replayAudioMuted: Bool? = false
    var replayMediaEligible = true
    var replayTransportReady = true
    var response: Int32 = 0
    var commands: [String] = []
    var held = -1
    var acceptsHeld = true
    func setSubtitleTrack(_ id: Int, visible: Bool) {
        guard acceptsHeld else { return }
        primarySubtitleID = visible ? id : -1
        held = visible ? -1 : id
    }
    func command(_ command: String, checkForErrors: Bool, returnValueCallback: ((Int32) -> Void)?) {
        commands.append(command)
        returnValueCallback?(response)
    }
    func replaySubtitleAvailable(_ track: Int) -> Bool { track == 9 }
}

@MainActor final class AVPlayerEngineController: TestDriver {
    final class Item {
        var canStepForward = false
        var canStepBackward = false
        var steps: [Int] = []
        func step(byCount count: Int) { steps.append(count) }
    }
    var replayStepItem: Item? = Item()
    var replayMediaEligible = true
    var replayTransportReady = true
    var replaySelectionRevision: UInt64 = 77
    var replaySelectedSubtitle = -1
    var seekable: [NSValue] = []
    var remux = false
    func replayAllowsSeek(from start: Double, through end: Double) -> Bool {
        AVReplayPolicy.covers(seekable, from: start, through: end, remux: remux)
    }
    var replayAudioMuted = false
    func replaySubtitleAvailable(_ track: Int) -> Bool { track == 0 }
    func applyReplaySubtitle(_ id: Int) { replaySelectedSubtitle = id }
}

#if VORTX_AETHER_ENGINE
@MainActor final class AetherEngineController: TestDriver {
    var replayMediaEligible = true
    var replayTransportReady = true
    var replayAudioMuted: Bool? = false
}
#endif

@main @MainActor enum PlayerReplayDriverTests {
    static func main() {
        let other: any PlayerEngine = TestDriver()
        precondition(!other.replayEligible && !other.replayReady && !other.canStepReplayFrame(1) && other.replayMute == nil)
        let mpv = MPVMetalViewController()
        let video: any PlayerEngine = mpv
        precondition(video.replayEligible && !video.stepReplayFrame(1))
        video.restoreReplaySubtitle(hidden: 9)
        precondition(mpv.held == 9)
        mpv.primarySubtitleID = 8
        mpv.acceptsHeld = false
        video.restoreReplaySubtitle(hidden: 9)
        precondition(mpv.primarySubtitleID == -1, "a revoked hold must not leave a temporary track visible")
        mpv.replayStepReady = true
        precondition(video.canUseReplaySubtitle(9) && !video.canUseReplaySubtitle(3))
        precondition(!video.stepReplayFrame(2) && video.stepReplayFrame(1) && video.stepReplayFrame(-1))
        mpv.response = -1
        precondition(!video.stepReplayFrame(1))
        precondition(mpv.commands == ["frame-step", "frame-back-step", "frame-step"])
        func range(_ start: Int64, _ duration: Int64) -> NSValue {
            NSValue(timeRange: .init(start: .init(value: start, timescale: 1),
                                     duration: .init(value: duration, timescale: 1)))
        }
        let av = AVPlayerEngineController()
        let native: any PlayerEngine = av
        precondition(!native.permitsReplay(from: 10, through: 20))
        av.seekable = [range(0, 10), range(20, 15)]
        precondition(!native.permitsReplay(from: 5, through: 25))
        precondition(!native.permitsReplay(from: 20, through: 35))
        precondition(native.permitsReplay(from: 20, through: 34.9))
        av.seekable = [range(10, 10), range(0, 10), range(19, 5)]
        precondition(native.permitsReplay(from: 2, through: 23))
        precondition(!native.permitsReplay(from: .nan, through: 3))
        av.seekable = [NSValue(timeRange: .invalid), NSValue(timeRange: .zero)]
        precondition(!native.permitsReplay(from: 0, through: 0))
        av.remux = true
        precondition(native.permitsReplay(from: 90, through: 100))
        let hosted = URL(string: "https://example.invalid/stream.m3u8")!
        precondition(!AVReplayPolicy.localLegible(hosted, restrictions: .forbidAll))
        precondition(!AVReplayPolicy.localLegible(URL(fileURLWithPath: "/clip.m3u8"), restrictions: .forbidAll))
        precondition(!AVReplayPolicy.localLegible(URL(fileURLWithPath: "/clip.mp4"), restrictions: []))
        precondition(AVReplayPolicy.localLegible(URL(fileURLWithPath: "/clip.mp4"), restrictions: .forbidAll))
        av.replayMediaEligible = false
        precondition(!native.replayEligible)
        av.replayMediaEligible = true
        precondition(!native.canStepReplayFrame(1) && !native.canStepReplayFrame(-1))
        av.replayStepItem?.canStepForward = true
        precondition(native.stepReplayFrame(1) && !native.stepReplayFrame(-1))
        av.replayStepItem?.canStepBackward = true
        precondition(native.stepReplayFrame(-1) && av.replayStepItem?.steps == [1, -1])
        av.replayStepItem = nil
        precondition(!native.stepReplayFrame(1) && native.replaySubtitleRevision == 77)
        native.setReplaySubtitle(0)
        precondition(native.replayPrimaryID == 0 && native.canUseReplaySubtitle(0))
        native.setReplaySubtitle(-1)
        precondition(native.replayPrimaryID == -1)
        #if VORTX_AETHER_ENGINE
        let bridge: any PlayerEngine = AetherEngineController()
        precondition(bridge.replayEligible && bridge.replayReady && bridge.canUseReplaySubtitle(0) && !bridge.canUseReplaySubtitle(100_000))
        precondition(!bridge.canStepReplayFrame(1) && !bridge.stepReplayFrame(-1))
        #endif
        print("PASS exact native frame dispatch, unsupported drivers and selection routing")
    }
}

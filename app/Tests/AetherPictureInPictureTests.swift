// Simulation of display-layer identity and AVKit callback order. The driver,
// SDK source binding, KVO and callback mailbox are actual production methods.
import Foundation

final class AVPlayer { var currentItem: AVPlayerItem? }
final class AVPlayerItem {}
final class AVPlayerLayer { var player: AVPlayer? }
protocol AVPictureInPictureControllerDelegate {}
final class AVPictureInPictureController: NSObject {
    @MainActor static var supported = true
    @MainActor static func isPictureInPictureSupported() -> Bool { supported }
    weak var delegate: AVPlayerPiPDelegateBridge?
    @objc dynamic var isPictureInPicturePossible = false
    @objc dynamic var isPictureInPictureActive = false
    var contentSource: NSObject? = NSObject()
    var canStartPictureInPictureAutomaticallyFromInline = true
    var starts = 0, stops = 0
    init(playerLayer: AVPlayerLayer? = nil) {}
    func startPictureInPicture() { starts += 1 }
    func stopPictureInPicture() { stops += 1 }
}
final class SoftwarePiPSource {
    var creations = 0
    func makePictureInPictureController() -> AVPictureInPictureController? {
        creations += 1
        return AVPictureInPictureController()
    }
}

@main enum AetherPictureInPictureTests {
    @MainActor static func drain() async {
        // Allow both deferred source reads and a subsequent delegate mailbox drain.
        for _ in 0..<3 { await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } } }
    }

    @MainActor static func main() async {
        let kit = FixtureKit(), driver = AetherPictureInPicture()
        let engine = kit.engine
        var mounted: AVPictureInPictureController?
        var admitted = true
        var failures = 0
        func check(_ name: String, _ result: Bool) {
            print(result ? "PASS" : "FAIL", name)
            if !result { failures += 1 }
        }
        kit.install()
        kit.onPictureInPicture = { [weak kit] value in
            mounted = value as? AVPictureInPictureController
            guard let mounted else { driver.invalidate(); return }
            driver.attach(mounted) { controller, active in
                guard !active || admitted else { return false }
                return kit?.setPictureInPictureActive(active, controller: controller) == true
            }
        }
        let player = AVPlayer(), layer = AVPlayerLayer()
        engine.currentAVPlayer = player
        engine.nativePlayerLayer = layer
        engine.videoRoute = .audio
        await drain()
        check("audio-only never offers PiP", mounted == nil)
        engine.videoRoute = .loopback
        await drain()
        check("unrelated native layer cannot be claimed", mounted == nil)
        layer.player = player
        kit.refresh()
        await drain()
        check("a layer without a physical item cannot be claimed", mounted == nil)
        let firstItem = AVPlayerItem()
        player.currentItem = firstItem
        engine.currentAVPlayerItem = firstItem
        engine.hasFirstFrameReadyForDisplay = false
        kit.refresh()
        await drain()
        check("first frame must exist", mounted == nil)
        AVPictureInPictureController.supported = false
        engine.hasFirstFrameReadyForDisplay = true
        kit.refresh()
        await drain()
        check("unsupported device has no button", mounted == nil)
        AVPictureInPictureController.supported = true
        engine.videoRoute = .remoteBypass
        await drain()
        guard let preflight = mounted else { fatalError("initial layer attachment") }
        preflight.isPictureInPicturePossible = true
        await drain()
        let secondItem = AVPlayerItem()
        player.currentItem = secondItem
        check("an unreported item swap blocks a tap on the old layer", !driver.startPictureInPicture())
        engine.currentAVPlayerItem = secondItem
        engine.hasFirstFrameReadyForDisplay = false
        await drain()
        check("an item without a frame stays unavailable on the same layer",
              mounted == nil && !driver.startPictureInPicture() && !engine.pictureInPictureActive)
        engine.hasFirstFrameReadyForDisplay = true
        kit.refresh()
        await drain()
        guard let interim = mounted else { fatalError("second layer attachment") }
        check("a different item requires a different attachment", interim !== preflight)
        interim.isPictureInPicturePossible = true
        await drain()
        let thirdItem = AVPlayerItem()
        engine.currentAVPlayerItem = thirdItem
        player.currentItem = thirdItem
        await drain()
        check("a same-turn ready item swap still retires the prior controller",
              interim.delegate == nil && mounted !== interim)
        guard let unready = mounted else { fatalError("same layer replacement") }
        unready.isPictureInPicturePossible = true
        await drain()
        engine.hasFirstFrameReadyForDisplay = false
        check("a first-frame reset blocks immediate start without an item swap", !driver.startPictureInPicture())
        engine.hasFirstFrameReadyForDisplay = true
        kit.refresh()
        await drain()
        check("a rapid readiness reset rebinds even if the old controller is retained",
              mounted !== unready && mounted?.delegate != nil)
        guard let native = mounted, let callbacks = native.delegate else { fatalError("native attachment") }
        check("a controller alone is insufficient", !driver.isPictureInPicturePossible && !driver.startPictureInPicture())
        native.isPictureInPicturePossible = true
        await drain()
        #if TV_PIP_FIXTURE
        check("native player is eligible on Apple TV", driver.isPictureInPicturePossible)
        #else
        check("ready on the current native layer with explicit start only",
              driver.isPictureInPicturePossible && !native.canStartPictureInPictureAutomaticallyFromInline)
        #endif
        check("start arms Aether synchronously and latches", driver.startPictureInPicture()
              && engine.pictureInPictureActive && !driver.startPictureInPicture() && native.starts == 1)
        callbacks.pictureInPictureController(native, failedToStartPictureInPictureWithError: CocoaError(.featureUnsupported))
        await drain()
        check("failure rolls back PiP and the transition", !engine.pictureInPictureActive && !driver.isPictureInPictureTransitioning)
        check("retry is possible", driver.startPictureInPicture())
        callbacks.pictureInPictureControllerWillStartPictureInPicture(native)
        native.isPictureInPictureActive = true
        callbacks.pictureInPictureControllerDidStartPictureInPicture(native)
        await drain()
        engine.state = .paused
        kit.refresh()
        await drain()
        check("pause and foreground reevaluation retain the layer", mounted === native
              && driver.isPictureInPictureActive && engine.pictureInPictureActive)
        check("stop is not issued twice", driver.stopPictureInPicture() && !driver.stopPictureInPicture() && native.stops == 1)
        callbacks.pictureInPictureControllerWillStopPictureInPicture(native)
        native.isPictureInPictureActive = false
        callbacks.pictureInPictureControllerDidStopPictureInPicture(native)
        await drain()
        check("stop returns control to inline", !engine.pictureInPictureActive && !driver.isPictureInPictureActive)
        let software = SoftwarePiPSource()
        engine.softwarePiPSource = software
        engine.videoRoute = .software
        check("a changed source refuses stale taps before deferred reconciliation", !driver.startPictureInPicture()
              && !engine.pictureInPictureActive && native.starts == 2)
        await drain()
        check("overlapping playback owners fail closed", mounted == nil && software.creations == 0)
        engine.currentAVPlayer = nil
        engine.currentAVPlayerItem = nil
        await drain()
        #if TV_PIP_FIXTURE
        check("no tvOS sample-buffer start, even when SDK accepts it", mounted == nil && software.creations == 0)
        engine.videoRoute = .loopback
        engine.softwarePiPSource = nil
        engine.currentAVPlayer = player
        engine.currentAVPlayerItem = thirdItem
        engine.sourceDVProfile = 7
        await drain()
        check("native Profile 7 cannot offer Apple TV PiP", mounted == nil)
        engine.sourceDVProfile = 5
        engine.dolbyVisionConversion = .profile7ToProfile81
        await drain()
        check("Profile 7 corrected by the bitstream stays ineligible", mounted == nil)
        engine.dolbyVisionConversion = nil
        await drain()
        guard let beforePicker = mounted else { fatalError("native rebind after software") }
        kit.refreshPictureInPicture()
        await drain()
        check("unrelated admission events leave live attachments intact", mounted === beforePicker)
        driver.invalidate()
        kit.refreshPictureInPicture()
        await drain()
        check("an unlocked picker gets a new controller if AVKit retained the old one",
              mounted !== beforePicker && mounted?.delegate != nil && mounted?.starts == 0)
        guard let starting = mounted else { fatalError("unlock rebind") }
        starting.isPictureInPicturePossible = true
        await drain()
        check("ready native recovery accepts one request", driver.startPictureInPicture())
        let late = starting.delegate
        engine.sourceDVProfile = 7
        await drain()
        check("a pending start detaches its layer without stopping another app",
              mounted == nil && starting.contentSource == nil && starting.delegate == nil
              && starting.stops == 0 && !engine.pictureInPictureActive)
        engine.sourceDVProfile = nil
        await drain()
        guard let interrupted = mounted else { fatalError("fresh native recovery") }
        late?.pictureInPictureControllerDidStartPictureInPicture(starting)
        interrupted.isPictureInPicturePossible = true
        await drain()
        check("retired delegate cannot rearm a new source",
              !engine.pictureInPictureActive && !driver.isPictureInPictureActive && driver.startPictureInPicture())
        interrupted.isPictureInPictureActive = true
        interrupted.delegate?.pictureInPictureControllerDidStartPictureInPicture(interrupted)
        await drain()
        #else
        guard let sw = mounted else { fatalError("software attachment") }
        sw.isPictureInPicturePossible = true
        kit.refresh()
        await drain()
        check("software controller attaches exactly once", mounted === sw && software.creations == 1 && driver.startPictureInPicture())
        let late = sw.delegate
        let replacement = SoftwarePiPSource()
        engine.softwarePiPSource = replacement
        await drain()
        check("replacement during startup retires the previous controller",
              sw.stops == 1 && sw.delegate == nil && !engine.pictureInPictureActive && replacement.creations == 1)
        late?.pictureInPictureControllerDidStartPictureInPicture(sw)
        callbacks.pictureInPictureControllerDidStartPictureInPicture(native)
        await drain()
        check("late callbacks cannot arm the new mount", !driver.isPictureInPictureActive && !engine.pictureInPictureActive)
        guard let interrupted = mounted else { fatalError("new attachment") }
        interrupted.isPictureInPicturePossible = true
        await drain()
        check("replacement source owns its own start", driver.startPictureInPicture())
        interrupted.isPictureInPictureActive = true
        interrupted.delegate?.pictureInPictureControllerDidStartPictureInPicture(interrupted)
        await drain()
        check("active software PiP uses the current controller",
              driver.isPictureInPictureActive && engine.pictureInPictureActive)
        #endif
        engine.state = .loading
        kit.refresh()
        await drain()
        check("an interrupted session tears down active PiP", interrupted.stops == 1
              && !engine.pictureInPictureActive && !driver.isPictureInPictureActive && mounted == nil)
        engine.state = .playing
        kit.refresh()
        await drain()
        guard let last = mounted else { fatalError("recovery attachment") }
        check("resuming creates a fresh session and does not auto-start", last !== interrupted && last.starts == 0)
        last.isPictureInPicturePossible = true
        await drain()
        admitted = false
        check("retired playback authority refuses start", !driver.startPictureInPicture() && last.starts == 0)
        kit.refresh()
        kit.stop()
        await drain()
        check("queued source work cannot revive a stopped mount",
              mounted == nil && !driver.isPictureInPicturePossible && !engine.pictureInPictureActive)
        if failures != 0 { exit(1) }
    }
}

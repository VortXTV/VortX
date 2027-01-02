import AppKit
import Foundation
import os

// Compiles the complete maintained controller and real runtime protocol. Only the external
// engine, fetch transport and chrome collaborators are fake; no controller method is copied.
@MainActor protocol PlayerEngine: AnyObject {}
struct PlayerLoadToken: Equatable, Sendable { let id = UUID() }
@MainActor protocol MPVPlayerDelegate: AnyObject {
    func propertyChange(propertyName: String, data: Any?, loadToken: PlayerLoadToken)
}
struct PlayerTimePositionEvent {
    let seconds: Double
    let loadToken: PlayerLoadToken
    let positionSettled: Bool
}
struct MPVTrack {
    let id: Int; let type: String; let title: String; let lang: String; let selected: Bool; let forced: Bool
    var unavailableReason: String? = nil
    var isAddedSubtitle = false
    var subtitleCodec: String? = nil
}
struct MPVChapter { let title: String; let start: Double }
enum AudioOutputMode { case automatic }
enum MPVProperty {
    static let endFileEof = "eof", endFileError = "error", timePos = "time", duration = "duration"
    static let seekable = "seekable", pausedForCache = "cache-paused", demuxerCacheTime = "cache-time"
    static let trackList = "tracks", pause = "pause", speed = "speed"
}
// Isolated preference collaborator: the complete source setter can be tested without
// touching UserDefaults.standard or any installed application's preferences.
@MainActor enum UserDefaults {
    static let standard = DisposablePreferences()
}
@MainActor final class DisposablePreferences {
    var values: [String: String] = [:]
    func set(_ value: String, forKey key: String) { values[key] = value }
}
// The viewer turned "Keep playing in background" off on an iPhone; the choice syncs to every device. Only iOS
// follows it, so this macOS build must not read it: the engine default stays on here.
enum PlaybackSettings { static let keepPlayingInBackground = false }
@MainActor final class SubtitleOverlayView: NSView {
    var text: String?
    func setText(_ text: String?) { self.text = text }
    func applyStyle() {}
}
enum SubtitleFileFetcher {
    struct Pending: Sendable { let done: @Sendable (Data?) -> Void }
    private static let requests = OSAllocatedUnfairLock(initialState: [Pending]())
    static func fetch(_ url: URL, timeout: TimeInterval, done: @escaping @Sendable (Data?) -> Void) {
        requests.withLock { $0.append(Pending(done: done)) }
    }
    static func completeFirst() {
        let pending = requests.withLock { $0.removeFirst() }
        pending.done(Data("1\n00:00:00,000 --> 00:00:01,000\nHello\n".utf8))
    }
}
@MainActor enum AetherEngineLoader {
    static var next: FakeAetherBridge!
    static func makePlayer() throws -> any VortXAetherBridging { next }
}
@MainActor class FakeAetherBridge: NSObject, VortXAetherBridging {
    struct Load { let start: Double?; let autoplay: Bool; let live: Bool; let keepsPlayingInBackground: Bool }
    var loads: [Load] = []
    var loadCompletions: [(NSError?) -> Void] = []
    var sidecars: [URL] = []
    var selections: [Int] = []
    var publishDuringStop = false
    var scrubRequests: [Double] = []
    var deliverScrub: ((NSImage) -> Void)?
    func requestScrubImage(at seconds: Double, current: @escaping () -> Bool,
                           completion: @escaping (NSImage) -> Void) {
        guard current() else { return }
        scrubRequests.append(seconds)
        deliverScrub = completion
    }
    static func makePlayer() throws -> any VortXAetherBridging { FakeAetherBridge() }
    let view = NSView()
    var onState: ((VortXAetherBridgeState, String?) -> Void)?
    var onTime: ((Double) -> Void)?
    var onDuration: ((Double) -> Void)?
    var onBuffering: ((Bool) -> Void)?
    var onBufferedPosition: ((Double) -> Void)?
    var onTracksChanged: (() -> Void)?
    var onFirstFrame: (() -> Void)?
    var onSubtitleText: ((String?) -> Void)?
    // Transport as AetherEngine 7.79.0 and later define it: a load with autoplay false mounts paused,
    // and a rate set while paused is stored for the next play() instead of starting playback.
    var isPaused = false
    var plays = 0
    var rates: [Double] = []
    func load(url: URL, headers: [String: String]?, live: Bool, startPosition: NSNumber?, autoplay: Bool,
              completion: @escaping (NSError?) -> Void) {
        requestedAudioDelaySeconds = nextDelay?() ?? 0
        nextDelay = nil
        loads.append(Load(start: startPosition?.doubleValue, autoplay: autoplay, live: live,
                          keepsPlayingInBackground: keepsPlayingInBackground))
        isPaused = !autoplay
        loadCompletions.append(completion)
        if !holdOpen { completion(nil) }
    }
    var holdOpen = false
    func cancelLoad() { nextDelay = nil }
    func play() { plays += 1; isPaused = false }
    func pause() { isPaused = true }
    func stop() {
        if publishDuringStop { onTime?(999); onSubtitleText?("retiring cue") }
    }
    var holdsSeek = false
    var seekCompletions: [() -> Void] = []
    /// Every seek the controller hands the engine, with whether it asked for an exact landing.
    var seekRequests: [(seconds: Double, exact: Bool)] = []
    func seek(to seconds: Double, exact: Bool, completion: (() -> Void)?) {
        seekRequests.append((seconds, exact))
        if holdsSeek, let completion { seekCompletions.append(completion) } else { completion?() }
    }
    func setRate(_ rate: Double) { rates.append(rate) }
    var sizeModes: [String] = []
    func setVideoSize(_ mode: String) { sizeModes.append(mode) }
    var requestedAudioDelays = [Double]()
    var requestedAudioDelaySeconds = 0.0
    private var nextDelay: (() -> Double)?
    func prepareAudioDelayForNextLoad(_ read: @escaping () -> Double) { nextDelay = read }
    func setAudioDelay(_ seconds: Double) {
        requestedAudioDelays.append(seconds)
        requestedAudioDelaySeconds = min(2, max(-2, seconds))
    }
    var volume = 1.0
    var currentTime = 0.0
    var duration = 600.0
    var canSeek = true
    var isSeeking = false
    // Outcome policy is tested against the actual wrapper in AetherPlayerObservationTests.
    var positionIsSettled: Bool { !isSeeking }
    var bufferedPosition = 0.0
    var audioTracks: [[String: Any]] = []
    var subtitleTracks: [[String: Any]] = []
    var activeAudioTrackID: NSNumber?
    var activeSubtitleTrackID: NSNumber?
    var onAudioSwitch: (() -> Void)?
    func selectAudioTrack(id: Int) { activeAudioTrackID = NSNumber(value: id); onAudioSwitch?() }
    func selectSubtitleTrack(id: Int) { selections.append(id); activeSubtitleTrackID = NSNumber(value: id) }
    func clearSubtitle() { selections.append(-1); activeSubtitleTrackID = nil; onSubtitleText?(nil) }
    var activeSecondarySubtitleTrackID: NSNumber?
    func selectSecondarySubtitleTrack(id: Int) { activeSecondarySubtitleTrackID = NSNumber(value: id) }
    func clearSecondarySubtitle() { activeSecondarySubtitleTrackID = nil }
    func cancelSubtitlePreparation() {}
    var removedExternalIDs: [Int] = []
    var onLocalCommit: (() -> Void)?
    func removeExternalSubtitleTrack(id: Int) { removedExternalIDs.append(id) }
    func selectLocalSubtitle(url: URL, title: String, lang: String, secondary: Bool,
        permitsPreparation: @escaping @MainActor () -> Bool,
        permitsCommit: @escaping @MainActor () -> Bool, committedTrack: @escaping @MainActor (Int) -> Void, finishedCommit: @escaping @MainActor () -> Void, completion: @escaping (Bool) -> Void) {
        guard permitsPreparation(), permitsCommit() else { completion(false); return }
        sidecars.append(url)
        committedTrack(100000 + sidecars.count)
        finishedCommit()
        if secondary { activeSecondarySubtitleTrackID = NSNumber(value: 100000 + sidecars.count) }
        else { activeSubtitleTrackID = NSNumber(value: 100000 + sidecars.count) }
        completion(true)
        onLocalCommit?()
    }
    func selectSidecarSubtitle(url: URL, headers: [String: String]?) { sidecars.append(url) }
    func setSubtitleDelay(_ seconds: Double) {}
    var videoWidth = 0, videoHeight = 0
    var videoFrameRate: NSNumber?
    var videoDynamicRange = "unknown"
    var mediaChapters: [[String: Any]] = []
    var videoFormat = "sdr", sourceVideoFormat = "sdr", audioDelivery = "pcm", videoRoute = "synthetic"
    var keepsPlayingInBackground = true
    var sourceDolbyVisionProfile: NSNumber?
    var videoDecoder: String?, audioDecoder: String?
    @objc var playbackReadings: [String: Any] = [:]
    var isDolbyVisionPresented = false
}
// This fixture delivers seek completion synchronously so the last actor hop can
// be revoked independently of the bridge's own dispatch guard.
@MainActor final class AdmittedBridge: FakeAetherBridge {
    @objc func authoriseNextLoad(_ current: @escaping () -> Bool) { precondition(current()) }
}
@MainActor final class ReportingBridge: FakeAetherBridge {
    var observations: [(VortXAetherSeekPhase, Double, Double) -> Void] = []
    @objc func seekReporting(to seconds: Double, exact: Bool,
        outcome: @escaping (VortXAetherSeekPhase, Double, Double) -> Void, completion: (() -> Void)?) {
        observations.append(outcome)
        seek(to: seconds, exact: exact, completion: completion)
    }
}
@MainActor final class Delegate: MPVPlayerDelegate {
    var properties: [String] = []
    var positions: [PlayerTimePositionEvent] = []
    var seekable: [Bool] = []
    var buffers: [Bool] = []
    func propertyChange(propertyName: String, data: Any?, loadToken: PlayerLoadToken) {
        properties.append(propertyName)
        if propertyName == MPVProperty.pausedForCache, let value = data as? Bool { buffers.append(value) }
        if let event = data as? PlayerTimePositionEvent { positions.append(event) }
        if propertyName == MPVProperty.seekable, let value = data as? Bool { seekable.append(value) }
    }
}
@MainActor final class Completion {
    private var result: Bool?
    private var waiter: CheckedContinuation<Bool, Never>?
    func record(_ value: Bool) { result = value; waiter?.resume(returning: value); waiter = nil }
    func value() async -> Bool {
        if let result { return result }
        return await withCheckedContinuation { waiter = $0 }
    }
}
@main @MainActor enum AetherEngineControllerBehaviorTests {
    static let source = URL(string: "https://example.invalid/movie.mkv")!
    static var checks = 0
    static func check(_ condition: Bool, _ message: String) {
        precondition(condition, message); checks += 1; print("PASS \(message)")
    }
    static func fresh() -> (AetherEngineController, FakeAetherBridge) {
        let fake = FakeAetherBridge(); AetherEngineLoader.next = fake
        let controller = AetherEngineController()
        controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: nil)
        return (controller, fake)
    }
    static func pending(_ controller: AetherEngineController) -> Completion {
        let completion = Completion()
        controller.addExternalSubtitle(url: "https://example.invalid/sub.srt", title: "English", lang: "eng",
            timeout: 2) { completion.record($0) }
        return completion
    }
    @MainActor private final class RefillBridge: FakeAetherBridge {
        var mounted = true
        var permitted = true
        var pauses = 0
        var notifying = false
        var reentered = false
        let admission = OSAllocatedUnfairLock(initialState: true)
        @objc func authoriseNextLoad(_ current: @escaping () -> Bool) { precondition(current()) }

        func sample(_ position: Double, ahead: Double) {
            currentTime = position
            playbackReadings = ["bufferStart": position - 1, "bufferEnd": position + ahead, "contiguousBuffer": ahead]
        }
        func buffering(_ value: Bool) {
            notifying = true
            onBuffering?(value)
            notifying = false
        }
        override func pause() {
            if notifying { reentered = true }
            pauses += 1
            super.pause()
            notifying = true
            onState?(.paused, nil)
            onTime?(currentTime + 1)
            notifying = false
        }
        override func play() {
            if notifying { reentered = true }
            super.play()
            notifying = true
            onState?(.playing, nil)
            notifying = false
        }
    }

    private static func refillSource(hint: Bool = true) -> (AetherEngineController, RefillBridge, Delegate) {
        let bridge = RefillBridge(), delegate = Delegate()
        AetherEngineLoader.next = bridge
        let controller = AetherEngineController(), admission = bridge.admission
        controller.ownsRefillSurface = { [weak bridge] in bridge?.mounted == true }
        controller.permitsRefill = { [weak bridge] in bridge?.permitted == true }
        controller.playDelegate = delegate
        controller.nextNativeMediaAdmission = { admission.withLock { $0 } }
        if hint { controller.nextCacheHint = .init(bytes: nil, seconds: 600, disc: true, dolbyVision: false, dualDisk: true) }
        controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: nil)
        bridge.sample(100, ahead: 2)
        bridge.onState?(.playing, nil); bridge.onFirstFrame?(); bridge.onTime?(100)
        return (controller, bridge, delegate)
    }

    private static func testRefill() async {
        // Rebuilding audio while paused can briefly make an already
        // running bridge report a settled 0:00. Keep the real playhead.
        for delay in [true, false] {
            let (engine, bridge, _) = refillSource()
            bridge.activeAudioTrackID = 1
            engine.pause()
            bridge.sample(190, ahead: 12)
            bridge.onTime?(190)
            let owner = engine.activeLoadToken
            if delay { engine.setAudioDelay(0.15) } else { engine.setAudioTrack(2) }
            bridge.onState?(.loading, nil)
            bridge.sample(0, ahead: 0)
            bridge.onState?(.paused, nil)
            bridge.onTime?(0)
            check(engine.admittedProgressPosition(0, owner: owner) == 190 && engine.playbackPositionSeconds == 190,
                  "leaving after a paused sound change keeps 3:10")
            engine.seek(by: 10)
            check(bridge.seekRequests.last?.seconds == 200 && bridge.isPaused,
                  "the next relative step uses the paused position")
            bridge.sample(200, ahead: 11)
            for _ in 0..<10 { await Task.yield() }
            bridge.onTime?(200)
            bridge.onState?(.loading, nil)
            engine.seek(to: 0)
            bridge.onState?(.loading, nil)
            bridge.sample(0, ahead: 10)
            for _ in 0..<10 { await Task.yield() }
            bridge.onTime?(0)
            check(engine.admittedProgressPosition(0, owner: owner) == 0,
                  "an intentional seek to the start still works after a rebuild")
            engine.stop()
        }
        let (cold, a, display) = refillSource()
        let owner = cold.activeLoadToken
        cold.seek(to: 240)
        a.sample(240, ahead: 2)
        let (warm, b, _) = refillSource()
        warm.seek(to: 101); b.sample(101, ahead: 1)
        let (stall, c, stallDisplay) = refillSource()
        c.buffering(true)
        try? await Task.sleep(for: .milliseconds(70))
        check(a.pauses == 1 && a.isPaused && display.buffers == [true] && display.properties.filter { $0 == MPVProperty.pause }.count == 1,
              "a cold landing waits as loading, with no synthetic viewer pause")
        check(cold.admittedProgressPosition(999, owner: owner) == 240 && display.positions.last?.seconds == 240,
              "the settled seek lands once and a reentrant pause clock cannot replace progress")
        check(b.pauses == 0 && c.pauses == 0, "a warm seek and an active real stall leave transport alone")
        c.buffering(false)
        check(c.pauses == 0, "the SDK buffering callback never re-enters transport")
        a.sample(240, ahead: 6)
        try? await Task.sleep(for: .milliseconds(170))
        check(a.plays == 1 && !a.isPaused && display.buffers == [true, false] && !a.reentered,
              "six contiguous seconds release the cold seek once")
        check(c.pauses == 1 && stallDisplay.buffers == [true] && !c.reentered,
              "an actual stop extends one continuous loading indication after recovery")
        stall.pause(); c.sample(100, ahead: 10)
        c.onState?(.paused, nil)
        try? await Task.sleep(for: .milliseconds(130))
        check(c.plays == 0 && c.isPaused && stallDisplay.buffers == [true, false]
              && stallDisplay.properties.filter { $0 == MPVProperty.pause }.count == 2,
              "an explicit pause takes ownership of an already held player")

        let sessions = (0..<14).map { refillSource(hint: $0 != 0) }
        sessions[1].1.permitted = false
        sessions[2].1.playbackReadings = [:]
        sessions[3].1.sample(594, ahead: 1)
        for (_, player, _) in sessions { player.buffering(true); player.buffering(false) }
        try? await Task.sleep(for: .milliseconds(80))
        check(sessions.prefix(4).allSatisfy { $0.1.pauses == 0 } && sessions.dropFirst(4).allSatisfy { $0.1.pauses == 1 },
              "no wait without the direct VOD hint, solo admission, known store range or time to refill")
        sessions[4].1.onState?(.ended, nil)
        sessions[5].1.onState?(.failed, "synthetic")
        sessions[6].1.admission.withLock { $0 = false }
        let retry = sessions[7].0
        retry.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: retry.activeLoadToken)
        sessions[8].0.stop()
        sessions[9].1.permitted = false
        sessions[10].1.mounted = false
        // The SDK can keep the same mount while rebuilding its audio path.
        for (_, player, _) in sessions[11...] {
            player.notifying = true
            player.onState?(.loading, nil)
            player.onState?(.paused, nil)
            player.notifying = false
        }
        sessions[12].0.pause()
        sessions[13].1.mounted = false
        for (_, player, _) in sessions { player.sample(100, ahead: 8) }
        try? await Task.sleep(for: .milliseconds(180))
        check(sessions[4...8].allSatisfy { $0.1.plays == 0 } && sessions[10].1.plays == 0,
              "EOF, error, revocation, same-token replacement and stop retire a hold without a late play")
        check(sessions[9].1.plays == 1 && !sessions[9].1.isPaused,
              "a newly shared session receives the playing intent without waiting for more packets")
        check(sessions[11].1.plays == 1 && !sessions[11].1.isPaused && !sessions[11].1.reentered
              && sessions[11].2.buffers == [true, false],
              "a same-mount reload while held restores play once, outside the state callback")
        check(sessions[12...].allSatisfy { $0.1.plays == 0 && $0.1.isPaused },
              "a viewer pause or removal during that reload still wins")
        withExtendedLifetime(warm) {}
    }
    static func main() async {
        await testRefill()
        do {
            let bridge = FakeAetherBridge()
            bridge.holdOpen = true
            bridge.duration = 0; bridge.canSeek = false; bridge.videoRoute = "none"
            bridge.playbackReadings = ["rangeConfirmed": true]
            AetherEngineLoader.next = bridge
            let controller = AetherEngineController()
            func open(_ url: URL, live: Bool = false) {
                controller.loadFile(url, headers: nil, live: live, audioSidecar: nil, reusing: nil)
            }
            open(source)
            check(controller.waitingForInitialMedia, "an unanswered remote probe has no media at deadline")
            for key in ["inputBytes", "sourceBytes", "cachedBytes", "contiguousBuffer", "container", "videoCodec", "pixels", "audioID"] {
                bridge.playbackReadings = [key: 1]
                check(!controller.waitingForInitialMedia, "media evidence rescues decoder fallback: " + key)
            }
            bridge.playbackReadings = [:]
            bridge.videoRoute = "software"
            check(!controller.waitingForInitialMedia, "a selected decoder may still fall back")
            bridge.videoRoute = "none"
            open(source)
            bridge.loadCompletions.first?(nil)
            check(controller.waitingForInitialMedia, "previous callback cannot settle the current load")
            bridge.loadCompletions.last?(nil)
            check(!controller.waitingForInitialMedia, "a completed open is not an unresponsive address")
            open(source, live: true)
            check(!controller.waitingForInitialMedia, "live playback unchanged")
            open(URL(fileURLWithPath: "/synthetic.mkv"))
            check(!controller.waitingForInitialMedia, "local playback unchanged")
            open(source)
            bridge.onFirstFrame?()
            check(!controller.waitingForInitialMedia, "never leave a source with a rendered frame")
            controller.stop()
        }
        do {
            let (controller, fake) = fresh(), delegate = Delegate()
            controller.playDelegate = delegate
            fake.onState?(.playing, nil)
            fake.onTime?(59); fake.onTime?(59.25)
            fake.onFirstFrame?(); fake.onTime?(60.25); fake.onTime?(60.25)
            check(delegate.buffers.isEmpty, "no spinner clear from a clock before first frame or static resume position")
            fake.onTime?(60.4); fake.onTime?(60.5); fake.onTime?(61)
            check(delegate.buffers == [false], "advancing rendered media clears initial spinner once without a buffering edge")
            fake.onBuffering?(true)
            fake.onTime?(61); fake.onTime?(61)
            fake.onState?(.paused, nil); fake.onTime?(61.2)
            fake.onState?(.playing, nil); fake.onTime?(61.5)
            fake.isSeeking = true; fake.onTime?(122); fake.onTime?(122.5)
            fake.isSeeking = false; fake.onTime?(123); fake.onTime?(400)
            check(delegate.buffers == [false, true], "real waits survive pauses, seeks and clock jumps")
            fake.onTime?(400.25); fake.onTime?(400.5)
            check(delegate.buffers == [false, true, false], "stale rebuffer flag ends once motion resumes")
            fake.onBuffering?(true); fake.onTime?(401)
            let oldTime = fake.onTime
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: controller.activeLoadToken)
            oldTime?(401.25)
            fake.onFirstFrame?(); fake.onState?(.playing, nil); fake.onTime?(401.5)
            check(delegate.buffers.last == true, "stale callbacks and prior samples cannot clear a replacement load")
            fake.onTime?(402)
            check(delegate.buffers == [false, true, false, true, false], "replacement load independently detects motion")
            fake.onBuffering?(true); fake.onTime?(402.5); fake.onState?(.failed, nil); fake.onTime?(403)
            check(delegate.buffers.last == true, "no inferred recovery after a terminal error")
        }
        do {
            let (controller, fake) = fresh()
            let bytes = PlayerLocalSubtitleSource(data: Data("guarded-local-cues".utf8), permitsUse: { true })
            let result = Completion()
            let owner = PlayerSubtitleAlignmentOwner(applicationEpoch: LegacyWatchOwnership.epoch)
            _ = controller.selectLocalExternalSubtitleAutomatically(bytes, title: "English", lang: "eng",
                owner: owner, expectedLoad: controller.activeLoadToken!, expectedRevision: controller.subtitleAlignmentRevision!) {
                if case .selectedWithoutAlignment = $0 { result.record(true) } else { result.record(false) }
            }
            check(await result.value(), "account-owned caption commits while admitted")
            fake.subtitleTracks = [[VortXAetherBridgeTrackKey.id: fake.activeSubtitleTrackID!.intValue]]
            fake.onAudioSwitch = {
                CredentialPublicationOutbox.permitsEffects.withLock { $0 = false }
                fake.activeSubtitleTrackID = nil
            }
            controller.setAudioTrack(50)
            CredentialPublicationOutbox.permitsEffects.withLock { $0 = true }
            fake.onTracksChanged?()
            let denied = controller.primarySubtitleID == -1
            controller.stop()
            check(denied, "a lost account publication lease prevents restoring an old external caption")
        }
        do {
            let (controller, fake) = fresh()
            fake.subtitleTracks = [7, 11].map { [VortXAetherBridgeTrackKey.id: $0] }
            controller.setSubtitleTrack(7)
            controller.setSecondarySubtitleTrack(11)
            fake.onAudioSwitch = { fake.activeSubtitleTrackID = nil; fake.activeSecondarySubtitleTrackID = nil }
            controller.setAudioTrack(42)
            let retained = controller.primarySubtitleID == 7 && controller.secondarySubtitleID == 11
            controller.setSubtitleTrack(-1)
            controller.setSecondarySubtitleTrack(-1)
            fake.onAudioSwitch = { fake.activeSubtitleTrackID = 7 }
            controller.setAudioTrack(43)
            let stayedOff = controller.primarySubtitleID == -1
            controller.setSubtitleTrack(7)
            fake.onAudioSwitch = { fake.onState?(.loading, nil) }
            controller.setAudioTrack(44)
            let rows = fake.subtitleTracks
            fake.subtitleTracks = []
            fake.activeSubtitleTrackID = nil
            fake.onTracksChanged?()
            await Task.yield()
            fake.onState?(.playing, nil)
            fake.subtitleTracks = rows
            fake.onTracksChanged?()
            let deferred = controller.primarySubtitleID == 7
            if !retained { print("FAIL audio switch lost selected primary and secondary captions") }
            if !stayedOff { print("FAIL audio switch re-enabled manual Off") }
            if !deferred { print("FAIL deferred same-source audio rebuild lost caption") }
            guard retained, stayedOff, deferred else { exit(1) }
            check(true, "audio switches preserve selected captions and Off through a deferred reload")
            controller.setSecondarySubtitleTrack(11)
            fake.onAudioSwitch = { fake.onTracksChanged?() }
            controller.setAudioTrack(47)
            fake.onState?(.loading, nil)
            fake.activeSubtitleTrackID = nil
            fake.activeSecondarySubtitleTrackID = nil
            fake.onState?(.playing, nil)
            let acknowledgedDual = controller.primarySubtitleID == 7 && controller.secondarySubtitleID == 11
            controller.setSubtitleTrack(-1)
            controller.setSecondarySubtitleTrack(-1)
            controller.setAudioTrack(48)
            fake.onState?(.loading, nil)
            fake.activeSubtitleTrackID = 7
            fake.onState?(.paused, nil)
            let acknowledgedOff = controller.primarySubtitleID == -1
            if !acknowledgedDual { print("FAIL early audio acknowledgement lost both captions on reload") }
            if !acknowledgedOff { print("FAIL early audio acknowledgement lost manual Off on reload") }
            guard acknowledgedDual, acknowledgedOff else { exit(1) }
            check(true, "an early audio acknowledgement cannot consume dual captions or Off before a reload")
            controller.setSubtitleTrack(7)
            fake.onAudioSwitch = { fake.onState?(.loading, nil) }
            controller.setAudioTrack(45)
            controller.setSubtitleTrack(-1)
            fake.onState?(.playing, nil)
            fake.onTracksChanged?()
            check(controller.primarySubtitleID == -1, "a newer manual Off wins over the deferred restoration")
            controller.setSubtitleTrack(7)
            controller.setAudioTrack(46)
            fake.activeSubtitleTrackID = nil
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: controller.activeLoadToken)
            fake.onState?(.playing, nil)
            fake.onTracksChanged?()
            check(controller.primarySubtitleID == -1, "same-token mount replacement retires pending caption restoration")
            fake.onAudioSwitch = nil
        }

        do {
            let (controller, fake) = fresh()
            check(!controller.replayMediaEligible, "replay waits for the first frame")
            fake.onFirstFrame?()
            fake.canSeek = false
            check(!controller.replayMediaEligible, "an unseekable source cannot replay")
            fake.canSeek = true
            fake.isSeeking = true
            check(controller.replayMediaEligible && !controller.replayTransportReady, "replay waits for seek settlement")
            fake.isSeeking = false
            controller.setMuted(true)
            check(controller.replayTransportReady && controller.replayAudioMuted == true, "replay sees the driver mute")
            controller.invalidateLoadToken()
            check(!controller.replayMediaEligible, "a retired mount cannot replay")
        }
        do {
            let (controller, fake) = fresh()
            var deliveries = 0
            func ask(_ time: Double) {
                controller.requestScrubImage(at: time, current: { true }) { _ in deliveries += 1 }
            }
            ask(4)
            fake.onFirstFrame?()
            controller.captureFrameJPEGData(maxWidth: 480) { precondition($0 == nil) }
            ask(5)
            check(fake.scrubRequests == [5], "scrub requests require a first frame and never run from automatic captures")
            let result = NSImage(size: NSSize(width: 8, height: 8))
            fake.deliverScrub?(result)
            ask(6)
            controller.invalidateLoadToken()
            fake.deliverScrub?(result)
            check(deliveries == 1, "a delayed local scrub image cannot escape its player mount")
        }
        do {
            VXProbe.enabled = true
            var ms: UInt64 = 0
            let trace = AetherPlaybackTrace(atLoad: true, now: { ms * 1_000_000 })
            ms = 10
            trace.firstFrame(route: "software")
            ms = 64
            trace.issue(1, input: .init(start: 60_000_000, reason: "skip-intro"), exact: true, target: 20, frontier: 16)
            ms = 76
            trace.observe(.began, target: 20, rendered: .nan)
            ms = 109
            trace.observe(.landed, target: 20, rendered: 19.75)
            trace.advancing(19.75)
            ms = 110
            trace.advancing(19.8); trace.advancing(20)
            ms = 117
            trace.buffering(true)
            ms = 119
            trace.buffering(false)
            let lines = VXProbe.records
            check(lines.count == 7 && lines[0].contains("mount_ms=10")
                && lines[1].contains("kind=skip exact=true frontier=beyond handler_ms=4")
                && lines[2].contains("queue_ms=12") && lines[3].contains("elapsed_ms=49 engine_ms=33 offset_ms=-250")
                && lines[4].contains("after_land_ms=1") && lines[5].contains("after_land_ms=8")
                && lines[6].contains("stage=post-land-buffer-end buffer_ms=2"),
                  "monotonic skip splits handler, queue, rendered, moving clock and later buffering")
            trace.issue(2, input: .init(start: 1, reason: "private-format"), exact: false, target: 35, frontier: .nan)
            trace.observe(.began, target: 35, rendered: .nan)
            trace.observe(.landed, target: 35, rendered: .infinity)
            trace.observe(.landed, target: 35, rendered: 35)
            ms += 20_001
            trace.buffering(true)
            check(VXProbe.records.last?.contains("stage=rendered") == true
                && VXProbe.records.filter { $0.contains("stage=rendered") }.count == 2
                && !VXProbe.records.contains(where: { $0.contains("private-format") }),
                  "invalid observations, late stalls and untrusted reasons never contaminate a skip trace")
            trace.issue(3, input: nil, exact: true, target: 10, frontier: 6)
            trace.observe(.began, target: 10, rendered: .nan)
            trace.observe(.landed, target: 10, rendered: 10)
            ms += 2
            trace.buffering(true)
            ms += 5
            trace.buffering(false); trace.buffering(true); trace.buffering(false)
            ms += 3
            trace.advancing(10.1); trace.advancing(10.2)
            let recovery = VXProbe.records.filter { $0.contains("seek=3 ") }
            check(recovery.count == 6 && recovery.last?.contains("stage=advancing after_land_ms=10") == true,
                  "buffer completion before a moving clock keeps the first advance and only one buffer pair")
            VXProbe.enabled = false; VXProbe.records.removeAll()
        }
        do {
            VXProbe.enabled = true
            var seconds: UInt64 = 0
            let trace = AetherPlaybackTrace(atLoad: true, now: { seconds * 1_000_000_000 })
            let fake = FakeAetherBridge()
            fake.videoRoute = "loopback"; fake.sourceVideoFormat = "dolbyVision"; fake.videoFormat = "dolbyVision"
            fake.sourceDolbyVisionProfile = 8; fake.videoWidth = 3840; fake.videoHeight = 1744
            fake.playbackReadings = ["presentationWidth": 3836, "presentationHeight": 1744,
                "servesMaster": true, "rangeConfirmed": false, "perFrameHDR": true, "container": "secret.test/session"]
            trace.samplePicture(fake)
            check(VXProbe.records.isEmpty, "no picture readings before the first frame")
            trace.firstFrame(route: fake.videoRoute)
            trace.samplePicture(fake)
            func pictures() -> [String] { VXProbe.records.filter { $0.contains("stage=picture ") } }
            check(pictures().count == 1 && pictures()[0].contains("playlist=master source=3840×1744 presentation=3836×1744")
                && pictures()[0].contains("input=dolbyVision dv_profile=8 renderer=dolbyVision confidence=sent")
                && pictures()[0].contains("per_frame_hdr=true edr=unknown potential_edr=unknown"),
                "first picture separates the source, the presentation and an unconfirmed HDR signal")
            fake.playbackReadings["rangeConfirmed"] = true
            seconds = 1; trace.samplePicture(fake)
            check(pictures().count == 1, "display diagnostics do not poll the kit on every tick")
            seconds = 2; trace.samplePicture(fake)
            seconds = 6; trace.samplePicture(fake)
            check(pictures().count == 2 && pictures().last?.contains("confidence=confirmed") == true,
                "late display confirmation is recorded once")
            fake.playbackReadings["servesMaster"] = false; fake.videoFormat = "hdr10"
            seconds = 15; trace.samplePicture(fake)
            check(pictures().last?.contains("playlist=media") == true && pictures().last?.contains("renderer=hdr10") == true,
                "a playlist fallback is distinguishable from the Dolby Vision request")
            fake.videoFormat = "secret-format"; fake.videoRoute = "secret-route"; fake.sourceVideoFormat = "secret-source"
            fake.videoWidth = -1; fake.playbackReadings["presentationHeight"] = Int.max
            fake.playbackReadings["perFrameHDR"] = "secret-metadata"
            seconds = 60; trace.samplePicture(fake)
            check(pictures().last?.contains("route=unknown playlist=unknown source=unknown presentation=unknown") == true
                && pictures().last?.contains("per_frame_hdr=unknown") == true
                && !VXProbe.records.joined().contains("secret"), "invalid picture readings and arbitrary bridge values never enter logs")
            fake.videoFormat = "hlg"
            seconds = 3600; trace.samplePicture(fake)
            check(pictures().count == 4, "picture samples end after a fixed startup budget")
            fake.currentTime = 120
            fake.videoRoute = "software"
            fake.playbackReadings = ["contiguousBuffer": 60.0, "cachedBytes": Int64(3200), "dropped": 8]
            func buffers() -> [String] { VXProbe.records.filter { $0.contains("stage=buffer ") } }
            trace.sampleCache(fake)
            seconds += 59; trace.sampleCache(fake)
            check(buffers().count == 1 && buffers()[0].contains("reason=first pos=120.00 ahead=60.00 bytes=3200 dropped=8"),
                  "first packet snapshot precedes the next minute")
            seconds += 1; trace.sampleCache(fake)
            trace.sampleCache(fake, waiting: true); trace.sampleCache(fake, waiting: true)
            seconds += 2; trace.sampleCache(fake, waiting: false); trace.sampleCache(fake, waiting: false)
            check(buffers().count == 4 && buffers()[1].contains("reason=minute")
                && buffers()[2].contains("reason=wait ") && buffers()[3].contains("waited_ms=2000"),
                "one report per minute and one pair per stall")
            VXProbe.enabled = false; VXProbe.records.removeAll()
        }
        do {
            let fake = ReportingBridge(); AetherEngineLoader.next = fake
            let controller = AetherEngineController()
            let token = controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: nil)
            controller.seekExactly(to: 10)
            check(fake.observations.isEmpty && VXProbe.records.isEmpty, "disabled diagnostics do not install seek observers")
            VXProbe.enabled = true
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: token)
            fake.onBuffering?(true); fake.onBuffering?(false); fake.onFirstFrame?(); fake.onFirstFrame?()
            check(VXProbe.records.filter { $0.contains("stage=first-frame ") }.count == 1
                && VXProbe.records.filter { $0.contains("stage=picture ") }.count == 1
                && !VXProbe.records.contains { $0.contains("stage=post-land") },
                "startup gets one first frame and cannot be counted as a post-landing stall")
            controller.seek(to: 25); controller.seekExactly(to: 25)
            check(fake.observations.count == 2, "enabled diagnostics request real outcomes")
            fake.observations[0](.began, 25, .nan); fake.observations[0](.landed, 25, 25)
            fake.observations[1](.began, 25, .nan)
            fake.onBuffering?(true); fake.onBuffering?(false)
            fake.observations[1](.stalled, 25, .nan)
            for _ in 0..<5 { await Task.yield() }
            check(!VXProbe.records.contains { $0.contains("stage=rendered") || $0.contains("stage=post-land") },
                  "completion, predecessor receipt and seek buffering do not imply landing or later stall")
            fake.observations[1](.landed, 25, 25.125)
            fake.onBuffering?(true); fake.onBuffering?(true); fake.onBuffering?(false)
            for stage in ["stage=seek-stalled ", "stage=rendered ", "stage=post-land-buffer ", "stage=post-land-buffer-end "] {
                check(VXProbe.records.filter { $0.contains(stage) }.count == 1, "independent bounded recording of \(stage)")
            }
            check(VXProbe.records.contains { $0.contains("offset_ms=125") }
                && VXProbe.records.allSatisfy { !$0.contains("example.invalid") && !$0.contains("synthetic") },
                "rendered offset measured without source data or untrusted route text")
            controller.seek(to: 11)
            let late = fake.observations.last
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: token)
            let count = VXProbe.records.count
            late?(.began, 11, .nan); late?(.landed, 11, 11)
            check(VXProbe.records.count == count, "delayed outcome after same-token replacement emits no timing")
            VXProbe.enabled = false; VXProbe.records.removeAll()
        }
        do {
            let (controller, fake) = fresh(), delegate = Delegate()
            controller.playDelegate = delegate
            let token = controller.activeLoadToken
            let frame = fake.onFirstFrame, time = fake.onTime, state = fake.onState
            let buffer = fake.onBuffering, duration = fake.onDuration, range = fake.onBufferedPosition
            let tracks = fake.onTracksChanged, text = fake.onSubtitleText
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: token)
            let initial = delegate.properties
            frame?(); time?(111); state?(.ended, nil); buffer?(true); duration?(222); range?(150); tracks?()
            text?("stale"); fake.loadCompletions[0](NSError(domain: "old", code: 5))
            check(delegate.properties == initial && controller.subtitleOverlay.text == nil,
                  "captured runtime callbacks cannot cross a same-token retry after it starts")
            fake.onTime?(1)
            check(delegate.positions.last?.positionSettled == false, "retired frame cannot settle a reused token")
            fake.onFirstFrame?(); fake.onTime?(2)
            check(controller.admittedProgressPosition(2, owner: token) == 2, "replacement owns its own progress")
        }
        for protected in [false, true] {
            let fake = AdmittedBridge(); AetherEngineLoader.next = fake
            let controller = AetherEngineController(), delegate = Delegate()
            let live = OSAllocatedUnfairLock(initialState: true)
            if protected { controller.nextNativeMediaAdmission = { live.withLock { $0 } } }
            controller.playDelegate = delegate
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: nil)
            check(fake.loads.count == 1, "seek fixture has an accepted load")
            fake.holdsSeek = true
            controller.seek(to: 55)
            fake.currentTime = 55
            fake.canSeek = false
            let count = delegate.properties.count
            fake.seekCompletions.removeFirst()()
            live.withLock { $0 = false }
            for _ in 0..<30 { await Task.yield() }
            if protected {
                check(delegate.properties.count == count, "retired seek cannot emit time or seekability after its actor hop")
            } else {
                check(delegate.positions.last?.seconds == 55 && delegate.seekable.last == false,
                      "ordinary seek without a native witness publishes the actual landing")
            }
        }
        do {
            let (controller, fake) = fresh()
            controller.nextNativeMediaAdmission = { true }
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: nil)
            check(fake.loads.count == 1, "a bridge without the admission selector cannot open a protected source")
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: nil)
            check(fake.loads.count == 2, "the older bridge remains available for ordinary playback")
        }
        do {
            // The background choice is set before every load, so nothing an earlier session left behind
            // decides it. Off iOS it is the engine default even with the synced iOS choice off.
            let (controller, fake) = fresh()
            fake.keepsPlayingInBackground = false
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: nil)
            check(fake.loads.last?.keepsPlayingInBackground == true,
                  "each load applies the platform background choice before it opens the source")
        }
        do {
            let (controller, fake) = fresh()
            controller.configureResumeOrigin(seconds: 312)
            controller.holdsNextLoadPaused = true
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: nil)
            check(controller.ownsLoadResumeOrigin(seconds: 312), "issued load owns its captured resume")
            check(!controller.ownsLoadResumeOrigin(seconds: 313), "a different request must not be suppressed")
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: nil)
            check(!controller.ownsLoadResumeOrigin(seconds: 312) && controller.ownsLoadResumeOrigin(seconds: 0),
                  "unrelated load retires old resume ownership")
            check(fake.loads[1].start == 312 && !fake.loads[1].autoplay, "configured load receives resume and paused intent")
            check(fake.loads[2].start == nil && fake.loads[2].autoplay, "next unrelated load consumes neither old intent")
        }
        do {
            // Up Next and resume mount paused. The load completion re-applies the chosen speed, and nothing
            // in the controller may start the held mount: no play(), and the speed goes through setRate only.
            let (controller, fake) = fresh()
            controller.setSpeed(1.5)
            let ratesBefore = fake.rates.count
            controller.holdsNextLoadPaused = true
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: nil)
            check(fake.loads.last?.autoplay == false && fake.isPaused, "held load mounts paused")
            check(Array(fake.rates.dropFirst(ratesBefore)) == [1.5], "paused mount re-applies the chosen speed once")
            check(fake.plays == 0 && fake.isPaused, "a holdsNextLoadPaused mount stays paused after load plus setRate(speed)")
            controller.setSpeed(2)
            check(fake.plays == 0 && fake.isPaused && fake.rates.last == 2, "a speed change while held paused never starts playback")
            controller.play()
            check(fake.plays == 1 && !fake.isPaused, "only an explicit play starts the held mount")
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: nil)
            check(fake.loads.last?.autoplay == true && !fake.isPaused && fake.rates.last == 2,
                  "the hold is one-shot and the next load keeps the chosen speed")
        }
        do {
            let (controller, fake) = fresh()
            controller.configureResumeOrigin(seconds: 150)
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: nil)
            controller.seek(to: 42)
            check(!controller.ownsLoadResumeOrigin(seconds: 150), "explicit seek supersedes load resume")
            controller.configureResumeOrigin(seconds: 150)
            controller.loadFile(source, headers: nil, live: true, audioSidecar: nil, reusing: nil)
            check(fake.loads.last?.start == nil && controller.ownsLoadResumeOrigin(seconds: 0),
                  "live load never receives the VOD resume")
            controller.invalidateLoadToken()
            check(!controller.ownsLoadResumeOrigin(seconds: 0), "retired load cannot suppress resume")
            controller.configureResumeOrigin(seconds: 250)
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: nil)
            controller.stop()
            check(!controller.ownsLoadResumeOrigin(seconds: 250), "stop retires resume ownership")
        }
        do {
            // Skip intro, skip credits and chapter jumps aim at a marked boundary, so they ask the engine
            // for an exact landing (on AV1 decoded in software a plain seek lands on a nearby keyframe).
            // Scrubbing and relative steps keep the fast keyframe seek.
            let (controller, fake) = fresh()
            controller.configureResumeOrigin(seconds: 150)
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: nil)
            controller.seekExactly(to: 92.5)
            check(fake.seekRequests.last.map { $0.seconds == 92.5 && $0.exact } == true,
                  "a skip or chapter jump reaches the engine as an exact seek")
            check(!controller.ownsLoadResumeOrigin(seconds: 150), "an exact seek supersedes the load resume like any seek")
            controller.seek(to: 40)
            check(fake.seekRequests.last.map { $0.seconds == 40 && !$0.exact } == true,
                  "a scrub keeps the fast keyframe seek")
            fake.currentTime = 40
            controller.seek(by: 10)
            check(fake.seekRequests.last.map { $0.seconds == 50 && !$0.exact } == true,
                  "a relative step keeps the fast keyframe seek")
            controller.seekExactly(to: -3)
            check(fake.seekRequests.last.map { $0.seconds == 0 && $0.exact } == true,
                  "an exact seek is clamped to the start like any seek")
            let issued = fake.seekRequests.count
            controller.seekExactly(to: .nan)
            controller.invalidateLoadToken()
            controller.seekExactly(to: 120)
            check(fake.seekRequests.count == issued, "an exact seek without a finite target or a live load never reaches the engine")
        }
        do {
            let (controller, fake) = fresh(), delegate = Delegate()
            let owner = controller.activeLoadToken!
            controller.playDelegate = delegate
            fake.onFirstFrame?(); fake.onTime?(100)
            fake.holdsSeek = true
            controller.seekStep(to: 110)
            controller.seekStep(to: 120)
            controller.seekStep(to: 130)
            controller.pause()
            fake.onTime?(101)
            check(fake.seekRequests.isEmpty && controller.stepPreviewTarget == 130,
                  "successive steps move the preview before any bridge seek")
            check(delegate.positions.last?.positionSettled == false && controller.admittedProgressPosition(130, owner: owner) == 100,
                  "a pre-jump tick cannot confirm an unissued step")
            try? await Task.sleep(for: .milliseconds(350))
            check(fake.seekRequests.count == 1 && fake.seekRequests.last.map { $0.seconds == 130 && !$0.exact } == true,
                  "a burst sends one fast seek to its final destination")
            check(fake.isPaused && fake.plays == 0, "a pause during the burst survives the seek")
            fake.currentTime = 129.75
            fake.seekCompletions.removeFirst()()
            for _ in 0..<5 { await Task.yield() }
            check(controller.stepPreviewTarget == nil && controller.admittedProgressPosition(130, owner: owner) == 129.75,
                  "only the actual settled landing replaces the step preview and progress")
        }
        do {
            let (manual, a) = fresh(), (remote, b) = fresh(), (retry, c) = fresh(), (exited, d) = fresh()
            manual.seekStep(to: 110); manual.seek(to: 17)
            remote.seekStep(to: 110); remote.seekExactly(to: 33)
            retry.seekStep(to: 110)
            retry.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: retry.activeLoadToken)
            exited.seekStep(to: 110); exited.stop()
            check(a.seekRequests.first?.seconds == 17 && b.seekRequests.first?.seconds == 33 && b.seekRequests.first?.exact == true,
                  "scrubs and exact commands supersede a queued step immediately")
            try? await Task.sleep(for: .milliseconds(350))
            check(a.seekRequests.count == 1 && b.seekRequests.count == 1 && c.seekRequests.isEmpty && d.seekRequests.isEmpty,
                  "a queued step never overrides newer commands or crosses a same-token reload or stop")
        }
        do {
            // The exact seek keeps the same settlement fence: completion alone never commits its target.
            let (controller, fake) = fresh()
            let owner = controller.activeLoadToken!
            fake.onFirstFrame?(); fake.onTime?(100)
            fake.holdsSeek = true
            controller.seekExactly(to: 300)
            fake.currentTime = 300; fake.isSeeking = true; fake.onTime?(300)
            fake.seekCompletions.removeFirst()()
            for _ in 0..<5 { await Task.yield() }
            check(controller.admittedProgressPosition(300, owner: owner) == 100,
                  "an exact seek's completion without a settled landing keeps the old witness")
            fake.isSeeking = false; fake.onTime?(300)
            check(controller.admittedProgressPosition(300, owner: owner) == 300,
                  "an exact seek's settled landing replaces the witness")
        }
        do {
            let (controller, fake) = fresh()
            let owner = controller.activeLoadToken!
            check(controller.admittedProgressPosition(500, owner: owner) == nil, "no pre-frame progress witness")
            fake.onFirstFrame?(); fake.onTime?(100)
            check(controller.admittedProgressPosition(500, owner: owner) == 100, "optimistic UI uses actual settled position")
            fake.holdsSeek = true
            controller.seek(to: 40)
            fake.currentTime = 40; fake.onTime?(40)
            check(controller.admittedProgressPosition(40, owner: owner) == 100,
                  "queued seek cannot replace the settled witness before completion")
            fake.isSeeking = true
            fake.seekCompletions.removeFirst()()
            for _ in 0..<5 { await Task.yield() }
            check(controller.admittedProgressPosition(40, owner: owner) == 100,
                  "completion without wrapper settlement cannot commit target")
            fake.isSeeking = false; fake.onTime?(39.75)
            check(controller.admittedProgressPosition(40, owner: owner) == 39.75,
                  "settled rendered clock replaces witness, including backward seek")
            controller.seek(to: 350)
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: nil)
            fake.seekCompletions.removeFirst()()
            for _ in 0..<5 { await Task.yield() }
            check(controller.admittedProgressPosition(350, owner: owner) == nil,
                  "retired seek completion cannot supply old-owner progress")
            check(controller.admittedProgressPosition(350, owner: controller.activeLoadToken) == nil,
                  "replacement load requires its own settled sample")
        }
        do {
            let (controller, fake) = fresh()
            let exitOwner = controller.activeLoadToken!
            fake.onFirstFrame?(); fake.onTime?(100)
            // TV leavePlayback captures/flushed this receipt before invalidateLoadToken.
            let exitPosition = controller.admittedProgressPosition(500, owner: exitOwner)
            controller.invalidateLoadToken()
            check(exitPosition == 100, "exit captures actual settled 100 instead of optimistic UI 500")
            check(controller.admittedProgressPosition(500, owner: exitOwner) == nil,
                  "onDisappear cannot acknowledge the retired exit a second time")
        }
        for id in [-1, 4] {
            let (controller, fake) = fresh(); let result = pending(controller)
            controller.setSubtitleTrack(id); SubtitleFileFetcher.completeFirst()
            check(!(await result.value()), "manual subtitle \(id) retires queued external request")
            check(fake.sidecars.isEmpty && fake.selections == [id], "manual subtitle \(id) remains selected")
        }
        do {
            let (controller, fake) = fresh(); let result = pending(controller)
            let token = controller.activeLoadToken!
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: token)
            SubtitleFileFetcher.completeFirst()
            check(!(await result.value()) && fake.sidecars.isEmpty, "same-token retry cannot admit a previous issue's subtitle")
        }
        do {
            let (controller, fake) = fresh(); let old = pending(controller); let latest = pending(controller)
            SubtitleFileFetcher.completeFirst()
            check(!(await old.value()), "newer external request retires the older one")
            SubtitleFileFetcher.completeFirst()
            check(await latest.value(), "latest current external request remains usable")
            check(fake.sidecars.count == 1 && FileManager.default.fileExists(atPath: fake.sidecars[0].path), "admitted external passes the actual local file to the engine")
            controller.stop()
            check(!FileManager.default.fileExists(atPath: fake.sidecars[0].path), "stop removes admitted temporary subtitle")
        }
        do {
            let (controller, fake) = fresh(); let result = pending(controller)
            controller.invalidateLoadToken(); SubtitleFileFetcher.completeFirst()
            check(!(await result.value()) && fake.sidecars.isEmpty, "invalidated load refuses late download")
        }
        for stateFirst in [true, false] {
            let (controller, fake) = fresh(), delegate = Delegate()
            controller.playDelegate = delegate
            let failure = NSError(domain: VortXAetherBridgeErrorDomain, code: VortXAetherBridgeErrorCode.loadFailed.rawValue)
            if stateFirst { fake.onState?(.failed, "Unavailable") }
            fake.loadCompletions[0](failure)
            if !stateFirst { fake.onState?(.failed, "Unavailable") }
            for _ in 0..<20 { await Task.yield() }
            check(delegate.properties == [MPVProperty.endFileError],
                  "state and load-completion failure share one terminal delivery in either order")
        }
        do {
            let (controller, fake) = fresh(); let delegate = Delegate(); controller.playDelegate = delegate
            fake.publishDuringStop = true; controller.stop()
            check(delegate.properties.isEmpty, "synchronous stop clock cannot publish under retiring owner")
            fake.onSubtitleText?("late cue")
            check(controller.subtitleOverlay.text == nil, "retired engine cannot resurrect text overlay")
        }
        do {
            let (controller, fake) = fresh(); let delegate = Delegate(); controller.playDelegate = delegate
            fake.onFirstFrame?()
            fake.isSeeking = true
            fake.onState?(.seeking, nil)
            fake.onState?(.playing, nil) // Aether transport is optimistic before physical landing.
            fake.onTime?(120)
            check(delegate.positions.last?.positionSettled == false, "optimistic playing cannot settle a physical seek")
            fake.isSeeking = false; fake.onTime?(120)
            check(delegate.positions.last?.positionSettled == true, "physical landing admits a settled position")
        }
        do {
            let (controller, fake) = fresh(); let delegate = Delegate(); controller.playDelegate = delegate
            fake.canSeek = false
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: nil)
            fake.onDuration?(600)
            check(delegate.seekable == [false], "early source metadata does not promise unready seekability")
            fake.canSeek = true; fake.onTime?(0); fake.onTime?(1)
            check(delegate.seekable == [false, true], "ready clock refreshes capability without duplicate notifications")
        }
        do {
            let (controller, fake) = fresh()
            controller.loadFile(source, headers: nil, live: true, audioSidecar: nil, reusing: nil)
            check(fake.loads.last?.live == true, "live input reaches the real runtime boundary")
            controller.setVideoSize("zoom"); controller.setVideoSize("stretch"); controller.setVideoSize("fit")
            check(fake.sizeModes == ["zoom", "stretch", "fit"], "video sizing commands reach the engine boundary")
            fake.videoDynamicRange = ""
            check(!controller.hdrAvailable, "empty format cannot claim HDR")
            fake.videoDynamicRange = "unknown"
            check(!controller.hdrAvailable, "unmeasured format cannot claim HDR")
            fake.videoWidth = 3840; fake.videoHeight = 2160; fake.videoDynamicRange = "pq"
            check(controller.hdrAvailable, "observed PQ presentation enables HDR")
            fake.subtitleTracks = [["id": 7, "language": "fra", "codec": "hdmv_pgs_subtitle"],
                                   ["id": 9, "language": "eng", "codec": "xsub"]]
            fake.activeSubtitleTrackID = 7
            let captions = controller.tracks(ofType: "sub")
            check(captions.first?.subtitleCodec == "hdmv_pgs_subtitle" && captions.first?.selected == true &&
                  captions.last?.unavailableReason != nil && fake.selections.isEmpty,
                  "inspection carries real subtitle encoding without selecting a blocked track")
            fake.audioTracks = [["id": 2, "language": "eng", "codec": "eac3", "channels": 6]]
            fake.activeAudioTrackID = 2
            let facts = controller.playbackMetadataFacts()
            check(facts.width == 3840 && facts.height == 2160 && facts.dynamicRange == .pq,
                  "observed picture dimensions and presented dynamic range populate metadata")
            check(facts.audioSelected && facts.audioCodec == "eac3" && facts.audioChannels == 6,
                  "selected audio facts use the bridge's actual selected ID")
            fake.activeAudioTrackID = nil
            check(!controller.playbackMetadataFacts().audioSelected, "absent selection never fabricates audio facts")
            fake.mediaChapters = [["title": "Intro", "start": 0.0], ["title": "Main", "start": 90.0], ["start": Double.nan]]
            check(controller.chapters().map(\.start) == [0, 90], "container chapters retain the seek axis and reject invalid timestamps")
            controller.invalidateLoadToken()
            check(controller.playbackMetadataFacts().pills.isEmpty, "retired metadata cannot describe a successor surface")
            check(controller.chapters().isEmpty && controller.mediaSummary().width == 0 && !controller.hdrAvailable,
                  "retired chapters, summary and HDR capabilities fail closed")
        }
        do {
            let (controller, fake) = fresh()
            fake.videoWidth = 3840; fake.videoHeight = 2160; fake.videoFrameRate = 23.976
            fake.videoFormat = "hdr10"; fake.sourceVideoFormat = "dolbyVision"
            fake.videoRoute = "software"; fake.videoDecoder = "VideoToolbox HEVC (HW)"
            fake.audioDelivery = "bridged"; fake.audioDecoder = "TrueHD → FLAC bridge"
            fake.audioTracks = [["id": 0, "codec": "truehd", "channels": 8, "title": "https://example.invalid/secret"]]
            fake.activeAudioTrackID = 0
            fake.playbackReadings = ["container": "matroska,webm", "videoCodec": "hevc",
                "pixelBuffer": "x420", "audioID": 0, "sampleRate": 44100, "layout": "7.1",
                "dropped": 0, "bitrateMbps": 18.25, "forwardBuffer": 8.5]
            func rows() -> [String: String] { Dictionary(uniqueKeysWithValues: controller.playbackStats()) }
            check(rows().isEmpty, "info never reads an unpresented mount")
            fake.bufferedPosition = 0.1
            fake.onFirstFrame?()
            check(rows()["Buffer"] == nil, "decoded frames are not a forward buffer")
            fake.playbackReadings["cachedBytes"] = Int64(8_000_000)
            check(rows()["Cached"] != nil && rows()["Buffer"] == nil, "bytes survive missing packet timestamps")
            fake.playbackReadings["contiguousBuffer"] = 8.5
            let live = rows()
            check(live["Container"] == "Matroska / WebM" && live["Video codec"] == "HEVC"
                && live["Resolution"] == "3840×2160" && live["Frame rate"] == "23.976 fps",
                "actual source and timing reach the readout")
            check(live["Input range"] == "Dolby Vision" && live["Renderer range"] == "HDR10"
                && live["Video decoder"] == "VideoToolbox HEVC (HW)" && live["Display buffer"] == "P010 (x420)",
                "a sample-buffer route can use hardware and change range before display")
            fake.playbackReadings["rangeConfirmed"] = false
            check(rows()["Renderer range"] == nil && rows()["Renderer request"] == "HDR10",
                "unconfirmed Aether range is shown as a renderer request only")
            fake.playbackReadings["rangeConfirmed"] = true
            check(rows()["Renderer request"] == nil && rows()["Renderer range"] == "HDR10",
                "a confirmed range replaces the tentative renderer request")
            check(live["Audio codec"] == "TrueHD" && live["Audio format"] == "8ch · 7.1 · 44.1 kHz"
                && live["Audio pipeline"] == "TrueHD → FLAC bridge" && live["Passthrough"] == nil,
                "track zero, native sample rate and bridge delivery remain distinct")
            check(live["Dropped"] == "0 total" && live["Stream bitrate"] == "18.25 Mbps"
                && live["Buffer"] == "8.5 s ahead", "real zero drops survive the telemetry boundary")
            fake.playbackReadings["queuedFrames"] = 20
            fake.playbackReadings["transferMbps"] = 14.0
            var readings: PlaybackMeterInput?
            _ = controller.playbackStats(readMeter: { readings = $0 })
            check(readings?.path == .sampleBuffer && readings?.ahead == 8.5 && readings?.bytes == nil &&
                  readings?.dropped == 0 && readings?.outputCount == 20 && readings?.activeTransferMbps == 14,
                  "packet telemetry never promotes the encoded bitrate to a transfer")
            fake.videoRoute = "remoteBypass"
            fake.playbackReadings["contiguousBuffer"] = nil
            fake.playbackReadings["cachedBytes"] = nil
            fake.bufferedPosition = 500; fake.currentTime = 8
            check(rows()["Video decoder"] == nil && rows()["Indicated bitrate"] == "18.25 Mbps"
                && rows()["Stream bitrate"] == nil && rows()["Buffer"] == nil,
                "native HLS does not prove decoder mode, measured rate or a continuous buffer")
            fake.videoRoute = "loopback"
            fake.playbackReadings["contiguousBuffer"] = 2.0
            check(rows()["Video decoder"] == nil && rows()["Stream bitrate"] == "18.25 Mbps"
                && rows()["Buffer"] == "2.0 s ahead", "native remux only uses the current loaded range")
            fake.playbackReadings["bufferStart"] = 6.0
            fake.playbackReadings["bufferEnd"] = 10.0
            fake.playbackReadings["inputBytes"] = Int64(2_000_000)
            _ = controller.playbackStats(readMeter: { readings = $0 })
            check(readings?.path == .hlsRemux && readings?.bytes == 2_000_000 && readings?.cached == 6...10,
                  "native telemetry reports item bounds and player input bytes separately from encoded bitrate")
            fake.isSeeking = true
            readings = nil
            _ = controller.playbackStats(readMeter: { readings = $0 })
            check(readings == nil, "seeking suspends packet and native sampling")
            check(rows()["Buffer"] == nil, "in-flight seeks hide old native buffer readings")
            fake.videoRoute = "software"
            check(rows()["Buffer"] == nil, "in-flight seeks hide old packet cache readings")
            fake.isSeeking = false
            fake.playbackReadings["audioID"] = 2
            fake.videoDecoder = "https://example.invalid/secret"; fake.audioDecoder = "user@example.invalid"
            fake.playbackReadings["container"] = "/Users/secret"
            fake.playbackReadings["bitrateMbps"] = Double.nan
            check(rows()["Audio format"] == "8ch" && rows()["Stream bitrate"] == nil
                && !rows().values.joined().contains("secret") && !rows().values.joined().contains("@"),
                "mismatched selection, untrusted strings and invalid metrics never leak")
            fake.audioDelivery = "droppedNoPipeline"; fake.activeAudioTrackID = nil
            check(rows()["Audio codec"] == nil && rows()["Delivery"] == "No audio pipeline",
                "a missing decoder cannot advertise a rendered track")
            controller.invalidateLoadToken()
            check(rows().isEmpty, "old engine rows retire synchronously")
        }
        do {
            let (controller, fake) = fresh()
            var offset: Double? = -0.2
            controller.audioDelayAtOpen = { offset }
            func open(_ expected: Double, retry: Bool = false, live: Bool = false) {
                controller.loadFile(source, headers: nil, live: live, audioSidecar: nil,
                                    reusing: retry ? controller.activeLoadToken : nil)
                check(fake.requestedAudioDelaySeconds == expected && fake.requestedAudioDelays.isEmpty,
                      "the output delay reaches the new file before the first frame without an extra seek")
            }
            open(-0.2)
            offset = -0.1
            open(-0.1, retry: true)
            offset = nil
            open(0, retry: true)
            offset = 2.1
            open(0)
            offset = .nan
            open(0)
            offset = 0.3
            open(0, live: true)
            open(0.3)
        }
        do {
            let (controller, fake) = fresh()
            let load = controller.activeLoadToken!
            fake.activeAudioTrackID = 0
            check(controller.audioDelayReading(for: load) == nil, "audio sync waits for a presented frame")
            fake.onFirstFrame?()
            let first = controller.audioDelayReading(for: load)
            check(first?.track == 0 && first?.seconds == 0, "the first audio track can use a zero-based index")
            check(controller.requestAudioDelay(0.4, whileCurrent: { true }), "current viewer can adjust audio")
            controller.setAudioDelay(.nan)
            check(fake.requestedAudioDelays == [0.4] && controller.audioDelayReading(for: load)?.seconds == 0.4,
                  "the menu uses the last finite request for this load")
            fake.activeAudioTrackID = nil
            check(controller.audioDelayReading(for: load) == nil, "no selected audio has no sync controls")
            fake.activeAudioTrackID = 1
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: load)
            fake.onFirstFrame?()
            let retry = controller.audioDelayReading(for: load)
            check(retry?.entry != first?.entry && retry?.seconds == 0.4 && retry?.track == 1,
                  "a retry keeps the request and retires the old control")
            check(fake.requestedAudioDelaySeconds == 0.4 && fake.requestedAudioDelays == [0.4],
                  "the retry opens with the requested delay without a second live adjustment")
            let next = controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: nil)
            fake.onFirstFrame?()
            check(controller.audioDelayReading(for: load) == nil && controller.audioDelayReading(for: next)?.seconds == 0,
                  "another load does not display the previous request")
            controller.invalidateLoadToken()
            controller.setAudioDelay(0.9)
            check(controller.audioDelayReading(for: next) == nil && fake.requestedAudioDelays == [0.4],
                  "a retired player cannot accept delay changes")
        }
        do {
            let (controller, fake) = fresh()
            let load = controller.activeLoadToken!
            final class Owner { var current = true }
            let owner = Owner()
            fake.activeAudioTrackID = 1
            fake.onFirstFrame?()
            check(controller.requestAudioDelay(-2.1, whileCurrent: { owner.current }) &&
                  fake.requestedAudioDelays == [-2], "live requests respect the engine limit")
            fake.requestedAudioDelaySeconds = -1.5
            check(controller.audioDelayReading(for: load)?.seconds == -1.5,
                  "the reported session option takes precedence over the previously issued request")
            owner.current = false
            check(!controller.requestAudioDelay(1, whileCurrent: { owner.current }),
                  "a retired viewer cannot issue a live change")
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: load)
            fake.onFirstFrame?()
            check(fake.requestedAudioDelaySeconds == 0 && fake.requestedAudioDelays == [-2],
                  "a retired viewer cannot carry audio delay into a retry")
            _ = controller.requestAudioDelay(0.7, whileCurrent: { true })
            _ = controller.requestAudioDelay(0, whileCurrent: { true })
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: load)
            fake.onFirstFrame?()
            check(fake.requestedAudioDelaySeconds == 0 && fake.requestedAudioDelays == [-2, 0.7, 0],
                  "reset discards the pending offset without an extra seek on retry")
            _ = controller.requestAudioDelay(0.2, whileCurrent: { true })
            controller.prepareAudioDelayRecovery(from: load)
            controller.nextNativeMediaAdmission = { false }
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: nil)
            check(controller.activeLoadToken == load && fake.requestedAudioDelaySeconds == 0.2,
                  "a refused recovery leaves the playing session alone")
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: nil)
            fake.onFirstFrame?()
            check(fake.requestedAudioDelaySeconds == 0,
                  "a refused recovery consumes its one-use request before another media load")
            _ = controller.requestAudioDelay(0.3, whileCurrent: { true })
            controller.prepareAudioDelayRecovery(from: load)
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: nil)
            check(fake.requestedAudioDelaySeconds == 0,
                  "a stale owner cannot authorise delay recovery from a different load")
        }
        do {
            let (controller, fake) = fresh()
            let token = controller.activeLoadToken!, revision = controller.subtitleAlignmentRevision!
            let original = controller.captureSubtitleContributionLoad(for: token)!
            let bytes = PlayerLocalSubtitleSource(data: Data("guarded-local-cues".utf8), permitsUse: { true })
            let result = Completion()
            _ = controller.selectLocalExternalSubtitleAutomatically(bytes, title: "English", lang: "eng",
                owner: nil, expectedLoad: token, expectedRevision: revision) {
                if case .selectedWithoutAlignment = $0 { result.record(true) } else { result.record(false) }
            }
            check(await result.value() && fake.sidecars.count == 1,
                  "shared local-byte picker route reaches actual Aether controller and completes after commit")
            let oldID = fake.activeSubtitleTrackID!.intValue, oldFile = fake.sidecars[0]
            fake.subtitleTracks = [[VortXAetherBridgeTrackKey.id: oldID]]
            check(controller.tracks(ofType: "sub").first?.isAddedSubtitle == true, "registered caption belongs under Added")
            fake.onAudioSwitch = { fake.activeSubtitleTrackID = nil }
            controller.setAudioTrack(51)
            check(controller.primarySubtitleID == oldID && fake.sidecars.count == 1,
                  "audio switches retain a permitted local caption without another file read or registration")
            fake.onAudioSwitch = nil
            let selectedAgain = Completion(); fake.onLocalCommit = { selectedAgain.record(true) }
            controller.setSubtitleTrack(oldID)
            check(await selectedAgain.value() && fake.sidecars.count == 2 && fake.removedExternalIDs.contains(oldID),
                  "registered external reselect uses original guarded bytes and a fresh prepared commit")
            check(!FileManager.default.fileExists(atPath: oldFile.path),
                  "retirement unregisters the original native external id before deleting its authorized input")
            let currentFile = fake.sidecars[1]
            controller.loadFile(source, headers: nil, live: false, audioSidecar: nil, reusing: token)
            check(!FileManager.default.fileExists(atPath: currentFile.path),
                  "same-token physical load replacement clears all predecessor registered subtitle files")
            check(!original.isCurrent && controller.captureSubtitleContributionLoad(for: token)!.isCurrent,
                  "same logical token never revives a retired physical subtitle-load receipt")
        }
        for id in [-1, 4] {
            let (controller, fake) = fresh()
            let token = controller.activeLoadToken!, revision = controller.subtitleAlignmentRevision!
            let bytes = PlayerLocalSubtitleSource(data: Data("guarded-local-cues".utf8), permitsUse: { true })
            let result = Completion()
            _ = controller.selectLocalExternalSubtitleAutomatically(bytes, title: "English", lang: "eng",
                owner: nil, expectedLoad: token, expectedRevision: revision) {
                if case .selectedWithoutAlignment = $0 { result.record(true) } else { result.record(false) }
            }
            controller.setSubtitleTrack(id)
            check(!(await result.value()) && fake.sidecars.isEmpty,
                  "Off or embedded selection before local preparation prevents any subsequent native commit")
        }
        print("\(checks) checks passed against the complete actual controller")
    }
}

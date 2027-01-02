import Foundation
internal import AetherEngine

// Exercise the TV track-list branch with the real controller, bridge, SDK adapter and
// @Published notifications. Bound the fixture even if Off keeps feeding itself back.
@main @MainActor final class AetherTVTrackPublicationTests: MPVPlayerDelegate {
    let player: AetherEngineController
    let engine: AetherEngine
    var appliedAutoTracks = false
    var pendingAudioReapply: Bool? = true
    var pendingSubtitleReapply: Bool?
    var audioTracks: [MPVTrack] = []
    var subtitleTracks: [MPVTrack] = []
    var automaticPasses = 0, explicitOffs = 0, publications = 0
    var delivered: [PlayerLoadToken] = []
    var inSelection = false, nested = false
    var terminals: [String] = []
    var stopOnTerminal = false
    func langName(_ value: String) -> String { value }

    init() throws {
        AetherEngineLoader.next = try VortXAetherBridgePlayer.makePlayer()
        engine = AetherEngine.latest!
        player = AetherEngineController()
        player.playDelegate = self
    }

    func propertyChange(propertyName: String, data: Any?, loadToken: PlayerLoadToken) {
        if propertyName == MPVProperty.endFileError || propertyName == MPVProperty.endFileEof {
            terminals.append(propertyName)
            if stopOnTerminal { player.stop() }
            return
        }
        guard propertyName == MPVProperty.trackList else { return }
        publications += 1
        delivered.append(loadToken)
        if inSelection { nested = true }
        guard publications <= 32 else { return }
        audioTracks = player.tracks(ofType: "audio")
        subtitleTracks = player.tracks(ofType: "sub")
        publishTrackDecisions() // Inserted from TVPlayerView by the runner.
    }

    func autoSelectTracks(applyAutomaticSelections: Bool) {
        if !audioTracks.isEmpty { pendingAudioReapply = nil }
        if pendingSubtitleReapply != nil {
            pendingSubtitleReapply = nil
            explicitOffs += 1
        } else if applyAutomaticSelections {
            automaticPasses += 1
        } else { return }
        // Both Off decisions reach the controller this way. The synthetic SDK
        // assigns nil even for a previously empty selection, just like @Published.
        player.setSubtitleTrack(-1)
    }

    func issue() async -> PlayerLoadToken {
        appliedAutoTracks = false
        player.holdsNextLoadPaused = true
        player.configureResumeOrigin(seconds: 12)
        let token = player.loadFile(URL(string: "https://example.invalid/movie.mp4")!,
            headers: nil, live: false, audioSidecar: nil, reusing: nil)
        await drain()
        return token
    }

    func drain() async {
        // No I/O, timers or detached decoding in this SDK. Allow a faulty
        // self-scheduling chain to run up to the fixture limit above.
        for _ in 0..<40 { await Task.yield() }
    }

    static func main() async throws {
        let test = try AetherTVTrackPublicationTests()
        let engine = test.engine
        test.player.nextAudioLanguages = ["zh-hant", "pt-br", "en"]
        let first = await test.issue()
        var failures = 0
        func check(_ passed: Bool, _ message: String) {
            if !passed { failures += 1 }
            print("\(passed ? "PASS" : "FAIL") \(message)")
        }
        check(!engine.lastOptions.autoplay && engine.currentTime == 12, "paused handoff opens at the captured playhead")
        check(engine.activatedAtLoad && engine.lastOptions.preferredAudioLanguages == ["zh-hant", "pt-br", "en"],
              "bare-layer activation and ordered regional audio are set before load")
        engine.audioTracks = []
        await test.drain()
        check(!test.appliedAutoTracks && test.automaticPasses == 0 && test.pendingAudioReapply != nil,
              "empty inventory preserves pending audio with no automatic Off (got \(test.automaticPasses))")
        check(test.publications == 1, "empty inventory settles after one callback (got \(test.publications))")

        test.publications = 0
        for _ in 0..<711 {
            engine.audioTracks = []
            engine.subtitleTracks = []
            engine.activeSubtitleTrackIndex = nil
        }
        await test.drain()
        check(test.publications == 1, "inventory burst publishes one snapshot (got \(test.publications))")
        test.publications = 0
        engine.audioTracks = [TrackInfo(id: 1, name: "Main")]
        engine.activeAudioTrackIndex = 1
        await test.drain()
        check(test.appliedAutoTracks && test.automaticPasses == 1 && test.pendingAudioReapply == nil,
              "first real tracks consume defaults and pending audio once")
        check(test.publications == 1, "automatic Off on an already clear track does not echo another callback")
        engine.subtitleTracks = [TrackInfo(id: 3, name: "English")]
        await test.drain()
        engine.subtitleTracks = [TrackInfo(id: 3, name: "English SDH")]
        await test.drain()
        check(test.subtitleTracks.first?.title == "English SDH" && test.automaticPasses == 1,
              "later subtitle metadata reaches the picker without replaying defaults")

        test.inSelection = true
        test.player.setSecondarySubtitleTrack(3)
        test.inSelection = false
        await test.drain()
        check(!test.nested && test.player.secondarySubtitleID == 3, "secondary selection cannot re-enter the picker")

        test.delivered = []
        engine.activeSubtitleTrackIndex = 3
        test.pendingSubtitleReapply = true
        let next = await test.issue()
        check(engine.lastOptions.preferredAudioLanguages.isEmpty, "one-off audio is consumed by one opening")
        engine.subtitleTracks = []
        await test.drain()
        check(first != next && test.delivered == [next] && test.explicitOffs == 1 && !test.appliedAutoTracks,
              "retired callbacks cannot clear the new load and an explicit Off survives empty discovery")
        engine.subtitleTracks = [TrackInfo(id: 9, name: "Next")]
        test.player.stop()
        await test.drain()
        check(test.delivered == [next], "stop discards queued inventory and all teardown publications")
        let wake = try AetherTVTrackPublicationTests()
        wake.player.nextAudioLanguages = ["original"]
        let parked = wake.player.loadFile(URL(string: "https://example.invalid/park.mp4")!,
            headers: nil, live: false, audioSidecar: nil, reusing: nil)
        await wake.drain()
        check(wake.engine.lastOptions.autoplay && wake.engine.lastOptions.preferredAudioLanguages.isEmpty,
              "originally autoplaying load keeps Original as a host disposition")
        wake.engine.state = .playing
        wake.player.pause()
        let bridge = wake.player.player!
        bridge.restoreForegroundVideo? { _ in true }
        await wake.drain()
        check(wake.engine.restoredAutoplay.isEmpty, "an intact pipeline is never reloaded")
        wake.engine.clock.currentTime = 158.75
        wake.engine.activeAudioTrackIndex = 7
        wake.engine.activeSubtitleTrackIndex = 4
        wake.engine.needsForegroundVideoRestore = true
        bridge.restoreForegroundVideo? { _ in true }
        bridge.restoreForegroundVideo? { _ in true }
        await wake.drain()
        check(wake.engine.restoredAutoplay == [false] && wake.engine.state == .paused &&
              wake.player.activeLoadToken == parked && wake.engine.currentTime == 158.75 &&
              wake.engine.activeAudioTrackIndex == 7 && wake.engine.activeSubtitleTrackIndex == 4 &&
              wake.engine.seekRequests.isEmpty, "one session-preserving reload without a fresh load, seek or Play")
        wake.engine.needsForegroundVideoRestore = true
        bridge.restoreForegroundVideo? { _ in true }
        wake.player.play()
        await wake.drain()
        check(wake.engine.restoredAutoplay == [false, false] && wake.engine.state == .playing,
              "parked Play waits for the paused rebuild")
        wake.engine.needsForegroundVideoRestore = true
        wake.engine.duringRestore = { [weak wake] in wake?.player.pause() }
        bridge.restoreForegroundVideo? { _ in true }
        wake.player.play()
        await wake.drain()
        check(wake.engine.state == .paused, "Pause during a rebuild supersedes the parked Play")
        wake.engine.duringRestore = nil
        wake.engine.needsForegroundVideoRestore = true
        bridge.restoreForegroundVideo? { playing in !playing }
        wake.player.play()
        await wake.drain()
        check(wake.engine.state == .paused, "revoked foreground play authority wins")
        wake.engine.needsForegroundVideoRestore = true
        bridge.restoreForegroundVideo? { _ in false }
        await wake.drain()
        check(wake.engine.needsForegroundVideoRestore, "revocation before restore keeps the source closed")
        bridge.restoreForegroundVideo? { _ in true }
        wake.player.play()
        wake.player.loadFile(URL(string: "https://example.invalid/new.mp4")!,
            headers: nil, live: false, audioSidecar: nil, reusing: parked)
        await wake.drain()
        check(wake.engine.restoredAutoplay.count == 4 && wake.engine.state == .loading &&
              wake.terminals.isEmpty, "a replacement using the same token retires the old restoration")
        wake.player.nextAudioLanguages = ["ko"]
        wake.player.stop()
        _ = await wake.issue()
        check(wake.engine.lastOptions.preferredAudioLanguages.isEmpty, "a stopped viewer leaves no queued language")
        wake.player.stop()
        let staged = try AetherTVTrackPublicationTests()
        _ = await staged.issue()
        staged.engine.audioTracks = []
        staged.engine.audioTracks = [TrackInfo(id: 5, name: "Main")]
        staged.engine.subtitleTracks = [TrackInfo(id: 6, name: "English")]
        await staged.drain()
        check(staged.publications == 1 && staged.automaticPasses == 1 &&
              staged.audioTracks.first?.id == 5 && staged.subtitleTracks.first?.id == 6,
              "same-turn discovery presents both inventories to the first automatic decision")
        staged.stopOnTerminal = true
        staged.engine.state = .error("Synthetic failure")
        check(staged.terminals.isEmpty, "teardown cannot run inside the failure setter")
        await staged.drain()
        check(staged.terminals == [MPVProperty.endFileError] && staged.engine.state == .idle &&
              staged.player.activeLoadToken == nil, "failure teardown leaves the original engine idle")

        let replacement = try AetherTVTrackPublicationTests()
        let owner = await replacement.issue()
        replacement.engine.state = .ended
        replacement.player.loadFile(URL(string: "https://example.invalid/retry.mp4")!,
            headers: nil, live: false, audioSidecar: nil, reusing: owner)
        await replacement.drain()
        check(replacement.terminals.isEmpty && replacement.player.activeLoadToken == owner,
              "a queued end cannot cross a physical retry with a reused token")
        replacement.engine.state = .error("Failed")
        replacement.engine.state = .error("Failed again")
        await replacement.drain()
        check(replacement.terminals == [MPVProperty.endFileError],
              "a physical load can request fallback only once")
        replacement.player.stop()
        if failures > 0 { exit(1) }
    }
}

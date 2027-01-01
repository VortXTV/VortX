// xcrun swiftc -swift-version 6 -parse-as-library app/Sources/Player/PlayerAudioDelayControl.swift \
//   app/Tests/PlayerAudioDelayControlTests.swift -o app/build/test-audio-delay && app/build/test-audio-delay
import Foundation

struct PlayerLoadToken: Equatable { let id = UUID() }
@MainActor final class CoreBridge { var profile = 1 }
struct PlaybackMutationTarget: Equatable {
    let id: Int
    @MainActor func stillOwnsCurrentContext(core: CoreBridge) -> Bool { core.profile == id }
}
@MainActor protocol PlayerEngine: AnyObject {
    var activeLoadToken: PlayerLoadToken? { get }
    func setAudioDelay(_ seconds: Double)
}
@MainActor final class MPVMetalViewController: PlayerEngine {
    var activeLoadToken: PlayerLoadToken? = PlayerLoadToken()
    var entry: Int64 = 1
    var track: Int? = 1
    var seconds = 0.6
    private var globalDelay = 0.0
    private var fileScoped = false

    func open(delay: Double?) {
        activeLoadToken = PlayerLoadToken()
        fileScoped = delay != nil
        seconds = delay ?? globalDelay
    }
    var writes = [Double]()

    func audioDelayReading(for load: PlayerLoadToken) -> (entry: Int64, track: Int, seconds: Double)? {
        guard activeLoadToken == load, let track else { return nil }
        return (entry, track, seconds)
    }

    func setAudioDelay(_ seconds: Double) {
        writes.append(seconds)
        self.seconds = seconds
        if !fileScoped { globalDelay = seconds }
    }
}

#if VORTX_AETHER_ENGINE
@MainActor final class AetherEngineController: PlayerEngine {
    final class Bridge { var requestedAudioDelaySeconds: Double? }
    let player: Bridge? = Bridge()
    var activeLoadToken: PlayerLoadToken? = PlayerLoadToken()
    var ready = true
    var writes = [Double]()

    func audioDelayReading(for load: PlayerLoadToken) -> (entry: Int64, track: Int, seconds: Double)? {
        guard ready, activeLoadToken == load else { return nil }
        return (1, 0, player?.requestedAudioDelaySeconds ?? 0)
    }

    func requestAudioDelay(_ seconds: Double, whileCurrent current: () -> Bool) -> Bool {
        guard ready, current() else { return false }
        player?.requestedAudioDelaySeconds = seconds
        writes.append(seconds)
        return true
    }

    func setAudioDelay(_ seconds: Double) { preconditionFailure("use the admitted Aether command") }
}
#endif

@main @MainActor enum PlayerAudioDelayControlTests {
    private static func verifyRecoveryActions() throws {
        for (path, stall) in [("app/Sources/PlayerScreen.swift", "recoverFromStall"),
                              ("app/SourcesTV/TVPlayerView.swift", "reloadAtPlayhead")] {
            let source = try String(contentsOfFile: path, encoding: .utf8)
            func body(_ name: String) -> Substring {
                let start = source.range(of: "private func " + name + "(")!.upperBound
                let end = source.range(of: "\n    }", range: start..<source.endIndex)!.lowerBound
                return source[start..<end]
            }
            let load = body("loadIntoPlayer")
            guard load.contains("prepareAudioDelayRecovery(from: audioRecoveryOwner)"),
                  body("retryLoad").contains("audioRecoveryOwner: recoveryOwner"),
                  body("healLoopbackMountOnForeground").contains("audioRecoveryOwner: owner"),
                  body(stall).contains("audioRecoveryOwner: audioRecoveryOwner"),
                  body(stall).contains("coordinator.player is AVPlayerEngineController"),
                  body(stall).contains("reusing: recoveryToken") else {
                print("FAIL missing same-source audio recovery in", path)
                exit(1)
            }
            if path.hasSuffix("PlayerScreen.swift") {
                precondition(body("loadRetryIntoPlayer").contains("audioRecoveryOwner: audioRecoveryOwner"))
                precondition(!body("reconcileAdvanceOnForeground").contains("audioRecoveryOwner:"))
            }
            let refresh = body("refreshOutputDelay")
            guard refresh.contains("PlayerOutputDelay(profile: profile.outputDelaySlot)"),
                  let observation = refresh.range(of: "delay.observeOutput(output.slot)"),
                  let supported = refresh.range(of: "guard !isAVPlayerActive"),
                  let apply = refresh.range(of: "delay.recall("),
                  observation.upperBound <= supported.lowerBound, supported.upperBound <= apply.lowerBound,
                  let kept = body("keepMountedEpisode").range(of: "switchingEpisode = false"),
                  body("keepMountedEpisode")[kept.upperBound...].contains("refreshOutputDelay()") else {
                print("FAIL output change during a player switch or cancelled Next in", path)
                exit(1)
            }
            precondition(source.contains("delay.opening(output?.seconds, session:"))
            precondition(source.contains("choice.save()") && source.contains("coordinator.audioDelay.restoreDefault()"))
            precondition(body("retryLoad").contains("coordinator.audioDelay.replayingEpisode = replayingEpisode"))
            precondition(body("audioDelayDefaults").contains("coordinator.audioDelay.matchesOutput(output.slot)"))
            precondition(body("audioDelayDefaults").contains("profile.canEdit"))
            if path.hasSuffix("PlayerScreen.swift") {
                precondition(source.contains("miniOutput.start { retireFloatingPlayback(); refreshFloatingPlayback(); refreshPlayerSound()"))
            }
            print("PASS same-source audio recovery and output defaults in", path)
        }
    }

    static func main() throws {
        try verifyRecoveryActions()
        let core = CoreBridge(), viewer = PlaybackMutationTarget(id: 1)
        let player = MPVMetalViewController(), replacement = MPVMetalViewController()
        let load = player.activeLoadToken
        func row() -> PlayerAudioDelayControl? {
            PlayerAudioDelayControl(player: player, viewer: viewer, revision: 1)
        }
        let original = row()!
        var speaker = "speaker"
        let drawn = PlayerAudioDelayControl(player: player, viewer: viewer, revision: 1,
                                            currentOutput: { speaker == "speaker" })!
        speaker = "TV"
        precondition(!drawn.isCurrent(player: player, viewer: viewer, core: core, revision: 1))
        precondition(!drawn.issue(.earlier, player: player, viewer: viewer, core: core, revision: 1))
        precondition(player.writes.isEmpty)
        func stale(_ candidate: MPVMetalViewController, viewer: PlaybackMutationTarget, revision: UInt64 = 1) -> Bool {
            !original.issue(.later, player: candidate, viewer: viewer, core: core, revision: revision)
        }
        replacement.activeLoadToken = load
        precondition(stale(replacement, viewer: viewer))
        player.activeLoadToken = nil
        precondition(row() == nil && stale(player, viewer: viewer))
        player.activeLoadToken = PlayerLoadToken()
        precondition(stale(player, viewer: viewer))
        player.activeLoadToken = load
        player.entry = 2
        precondition(stale(player, viewer: viewer))
        player.entry = 1
        player.track = nil
        precondition(row() == nil && stale(player, viewer: viewer))
        player.track = 2
        precondition(stale(player, viewer: viewer))
        player.track = 1
        core.profile = 2
        precondition(stale(player, viewer: viewer) && stale(player, viewer: PlaybackMutationTarget(id: 2)))
        core.profile = 1
        player.seconds = .nan
        precondition(row() == nil && stale(player, viewer: viewer))
        player.seconds = 0.2
        precondition(stale(player, viewer: viewer))
        player.seconds = 0.6
        precondition(stale(player, viewer: viewer, revision: 2))
        precondition(player.writes.isEmpty && replacement.writes.isEmpty)
        precondition(original.issue(.later, player: player, viewer: viewer, core: core, revision: 1))
        precondition(stale(player, viewer: viewer))
        precondition(row()!.issue(.earlier, player: player, viewer: viewer, core: core, revision: 1))
        precondition(row()!.issue(.reset, player: player, viewer: viewer, core: core, revision: 1))
        precondition(!row()!.issue(.reset, player: player, viewer: viewer, core: core, revision: 1))
        precondition(player.writes == [0.7, 0.6, 0])
        print("PASS audio delay ownership, readback, earlier, later and reset")
        for (limit, step) in [(60.0, PlayerAudioDelayControl.Step.later), (-60.0, .earlier)] {
            player.seconds = limit
            precondition(row()!.supports(limit) && !row()!.supports(row()!.requestedSeconds(step)))
            precondition(!row()!.issue(step, player: player, viewer: viewer, core: core, revision: 1))
        }
        player.seconds = 0
        precondition(player.writes == [0.7, 0.6, 0])
        let firstFrame = row()!
        precondition(firstFrame.requestedSeconds(.earlier) == -0.1 && firstFrame.requestedSeconds(.reset) == 0)
        precondition(!firstFrame.restore(-0.4, player: player, viewer: viewer, core: core, revision: 1, current: { false }))
        precondition(!firstFrame.restore(.nan, player: player, viewer: viewer, core: core, revision: 1, current: { true }))
        precondition(!firstFrame.restore(-0.4, player: player, viewer: viewer, core: core, revision: 2, current: { true }))
        precondition(firstFrame.restore(-0.4, player: player, viewer: viewer, core: core, revision: 1, current: { true }))
        precondition(!firstFrame.restore(0.5, player: player, viewer: viewer, core: core, revision: 1, current: { true }))
        precondition(player.writes == [0.7, 0.6, 0, -0.4])
        print("PASS live sync recall checks session, finite offset, revision and current readback")
        let sound = PlayerAudioDelaySession()
        let episode = "one", next = "two"
        func apply(_ session: String, saved: Double?) {
            sound.recall(saved, session: session, load: player.activeLoadToken!, player: player,
                         viewer: viewer, core: core, revision: 1)
        }
        player.writes = []
        player.seconds = 0
        player.track = nil
        apply(episode, saved: -0.2)
        precondition(player.writes.isEmpty && sound.needsRecall(player.activeLoadToken!))
        player.track = 1
        core.profile = 2
        apply(episode, saved: -0.2)
        precondition(player.writes.isEmpty && sound.needsRecall(player.activeLoadToken!))
        core.profile = 1
        apply(episode, saved: -0.2)
        apply(episode, saved: -0.2)
        precondition(player.writes == [-0.2] && !sound.needsRecall(player.activeLoadToken!))
        let saveButton = row()!
        precondition(saveButton.isCurrent(player: player, viewer: viewer, core: core, revision: 1))
        precondition(!saveButton.isCurrent(player: replacement, viewer: viewer, core: core, revision: 1))
        precondition(!saveButton.isCurrent(player: player, viewer: viewer, core: core, revision: 2))
        precondition(saveButton.issue(.later, player: player, viewer: viewer, core: core, revision: 1))
        precondition(!saveButton.isCurrent(player: player, viewer: viewer, core: core, revision: 1))
        sound.adjusted(-0.1, session: episode, load: player.activeLoadToken, overSaved: true)
        player.activeLoadToken = PlayerLoadToken()
        player.seconds = 0
        apply(episode, saved: -0.2)
        precondition(player.writes == [-0.2, -0.1, -0.1])
        player.activeLoadToken = PlayerLoadToken()
        apply(next, saved: -0.2)
        precondition(player.writes == [-0.2, -0.1, -0.1, -0.2])
        sound.adjusted(0, session: next, load: player.activeLoadToken, overSaved: true)
        player.activeLoadToken = PlayerLoadToken()
        apply(next, saved: -0.2)
        precondition(player.seconds == 0)
        player.activeLoadToken = PlayerLoadToken()
        apply("three", saved: -0.2)
        precondition(player.seconds == -0.2)
        player.activeLoadToken = PlayerLoadToken()
        apply("four", saved: nil)
        precondition(player.seconds == 0, "no carry-over on a reused player after clearing the default")
        let count = player.writes.count
        player.activeLoadToken = PlayerLoadToken()
        apply("five", saved: nil)
        precondition(player.writes.count == count && !sound.needsRecall(player.activeLoadToken!))
        print("PASS  pending audio, stale owner, once per load, manual edits through retry and next episode default")
        precondition(PlayerAudioDelaySession.fileOptions(nil, seconds: nil) == nil)
        precondition(PlayerAudioDelaySession.fileOptions("alang=en", seconds: .nan) == "alang=en")
        precondition(PlayerAudioDelaySession.fileOptions(nil, seconds: -0.3) == "audio-delay=-0.30")
        precondition(PlayerAudioDelaySession.fileOptions("start=127.250,alang=en", seconds: 0.2) ==
                     "start=127.250,alang=en,audio-delay=0.20")
        precondition(PlayerAudioDelaySession.fileOptions("start=0.000", seconds: 0) == "start=0.000,audio-delay=0.00")
        // A runtime change on an unscoped mpv file can survive later file-scoped loads.
        let hot = PlayerAudioDelaySession()
        let reused = MPVMetalViewController()
        func openOn(_ output: String, _ session: String, _ saved: Double?, changeOnly: Bool = false) {
            hot.observeOutput(output)
            if !changeOnly { reused.open(delay: hot.opening(saved, session: session)) }
            hot.recall(saved, session: session, load: reused.activeLoadToken!, player: reused,
                       viewer: viewer, core: core, revision: 1)
        }
        openOn("TV", episode, nil)
        openOn("speaker", episode, -0.2, changeOnly: true)
        precondition(reused.seconds == -0.2)
        openOn("speaker", next, -0.2)
        openOn("TV", next, nil, changeOnly: true)
        precondition(reused.seconds == 0)
        openOn("TV", "three", nil)
        precondition(reused.seconds == 0, "an old mpv global must not return on a later episode")

        let fileForTemporary = PlayerLoadToken()
        let untuned = PlayerAudioDelaySession()
        untuned.observeOutput("TV")
        untuned.adjusted(0.4, session: episode, load: fileForTemporary, overSaved: false)
        untuned.observeOutput("Headphones")
        precondition(untuned.opening(nil, session: episode) == 0.4, "an ordinary adjustment follows untuned outputs")
        precondition(untuned.opening(0, session: episode) == 0, "a saved zero is a calibrated output")
        precondition(untuned.opening(-0.3, session: episode) == -0.3)
        untuned.observeOutput("TV")
        player.activeLoadToken = fileForTemporary
        untuned.recall(0.4, session: episode, load: fileForTemporary, player: player, viewer: viewer, core: core, revision: 1)
        untuned.observeOutput("Headphones")
        precondition(untuned.opening(nil, session: episode) == 0, "saving during playback binds a correction to that speaker")
        untuned.observeOutput("TV")
        precondition(untuned.opening(0.4, session: episode) == 0.4)

        let switching = PlayerAudioDelaySession()
        switching.observeOutput("TV")
        switching.adjusted(0.3, session: episode, load: fileForTemporary, overSaved: false)
        switching.observeOutput("Bluetooth")
        switching.didSave(0)
        precondition(switching.opening(0, session: episode) == 0)
        switching.observeOutput("TV")
        precondition(switching.opening(nil, session: episode) == 0.3, "saving on a different output preserves the first correction")
        switching.observeOutput("Bluetooth")
        switching.adjusted(-0.1, session: episode, load: fileForTemporary, overSaved: true)
        precondition(switching.opening(0, session: episode) == -0.1)
        precondition(switching.opening(0, session: next) == 0, "a one-off adjustment to a saved output ends with the episode")
        switching.observeOutput("TV")
        precondition(switching.opening(nil, session: next) == 0.3)

        switching.observeOutput("Bluetooth")
        switching.restoreDefault()
        precondition(switching.opening(-0.2, session: next) == -0.2, "clearing a personal override restores the shared value")
        switching.observeOutput("TV")
        precondition(switching.opening(nil, session: next) == 0.3, "clearing another output preserves the first correction")

        let sitting = PlayerAudioDelaySession()
        sitting.observeOutput("TV")
        sitting.adjusted(-0.2, session: episode, load: fileForTemporary, overSaved: false)
        precondition(sitting.opening(nil, session: nil) == -0.2, "pending automatic or manual Next keeps session timing")
        precondition(sitting.opening(nil, session: next) == -0.2)
        reused.open(delay: nil)
        sitting.recall(nil, session: next, load: reused.activeLoadToken!, player: reused,
                       viewer: viewer, core: core, revision: 1)
        precondition(reused.seconds == -0.2, "an engine created for Next gets the same temporary correction")
        sitting.replayingEpisode = true
        precondition(sitting.opening(nil, session: next) == -0.2)
        sitting.replayingEpisode = false
        precondition(PlayerAudioDelaySession().opening(nil, session: next) == nil, "closing the player discards it")

        let start = PlayerAudioDelaySession()
        start.observeOutput("speaker A")
        precondition(start.opening(nil, session: episode) == nil, "an untouched player keeps its options")
        precondition(start.opening(-0.3, session: episode) == -0.3)
        let file = PlayerLoadToken()
        player.activeLoadToken = file
        player.seconds = -0.3
        func observe(_ saved: Double?) {
            start.recall(saved, session: episode, load: file, player: player, viewer: viewer, core: core, revision: 1)
        }
        let prior = player.writes.count
        observe(-0.3)
        precondition(!start.needsRecall(file) && player.writes.count == prior, "opening already applied the saved offset")
        start.adjusted(-0.1, session: episode, load: file, overSaved: true)
        player.seconds = -0.1
        start.observeOutput(nil)
        precondition(start.matchesOutput("speaker A") && !start.matchesOutput("TV"))
        precondition(start.opening(-0.3, session: episode) == -0.1, "a route gap must preserve one-off timing")
        start.replayingEpisode = true
        precondition(start.opening(-0.3, session: episode) == -0.3, "replay reads the default before its new ID exists")
        start.replayingEpisode = false
        precondition(start.opening(-0.3, session: episode) == -0.1, "a refused replay leaves the one-off adjustment intact")
        precondition(start.opening(-0.3, session: nil) == -0.3, "uncommitted next episode")
        precondition(start.opening(-0.3, session: episode) == -0.1, "cancelled handoff")
        precondition(start.opening(-0.3, session: next) == -0.3)
        start.observeOutput("speaker A")
        precondition(!start.needsRecall(file))
        start.observeOutput("TV")
        precondition(start.needsRecall(file))
        observe(nil)
        precondition(player.seconds == 0 && player.writes.count == prior + 1)
        start.observeOutput("speaker B")
        observe(0.2)
        precondition(player.seconds == 0.2)
        start.observeOutput("speaker A")
        observe(-0.3)
        precondition(player.seconds == -0.1, "returning to the original speaker restores this episode's correction")
        start.observeOutput("speaker B")
        start.adjusted(0.4, session: episode, load: file, overSaved: true)
        start.observeOutput("speaker A")
        precondition(start.opening(-0.3, session: episode) == -0.1)
        start.observeOutput("speaker B")
        precondition(start.opening(0.2, session: episode) == 0.4, "a retry keeps each output separate")
        start.observeOutput("speaker A")
        start.adjusted(-0.3, session: episode, load: file, overSaved: true)
        start.restoreDefault()
        precondition(start.needsRecall(file), "the active file must inherit again")
        observe(0.2)
        precondition(player.seconds == 0.2 && start.opening(0.2, session: episode) == 0.2)
        start.restoreDefault()
        observe(nil)
        precondition(player.seconds == 0, "clearing the last saved correction restores neutral timing")
        start.observeOutput("speaker B")
        observe(0.2)
        precondition(player.seconds == 0.4, "clearing A leaves B alone")
        let newLoad = PlayerLoadToken()
        player.activeLoadToken = newLoad
        start.recall(0.2, session: next, load: newLoad, player: player, viewer: viewer, core: core, revision: 1)
        precondition(player.seconds == 0.2 && start.opening(0.2, session: next) == 0.2)
        player.activeLoadToken = file
        let live = PlayerAudioDelaySession(), station = MPVMetalViewController()
        func tune(_ session: String, saved: Double?) {
            live.recall(saved, session: session, load: station.activeLoadToken!, player: station,
                        viewer: viewer, core: core, revision: 1, live: true)
        }
        station.open(delay: nil)
        tune("station A", saved: nil)
        precondition(station.writes.isEmpty)
        live.observeOutput("Bluetooth")
        tune("station A", saved: -0.2)
        precondition(station.seconds == -0.2)
        station.setAudioDelay(-0.1)
        live.adjusted(-0.1, session: "station A", load: station.activeLoadToken, overSaved: true, live: true)
        station.open(delay: 0)
        tune("station A", saved: -0.2)
        precondition(station.seconds == -0.1, "manual correction stays during the channel")
        station.open(delay: nil)
        station.setAudioDelay(0)
        live.stationOwnsDelay(station.activeLoadToken!, corrected: false)
        tune("station A", saved: -0.2)
        precondition(station.seconds == 0, "an explicit station zero wins on a new load")
        station.setAudioDelay(0.3)
        live.stationOwnsDelay(station.activeLoadToken!, corrected: true)
        station.open(delay: nil)
        tune("station B", saved: nil)
        precondition(station.seconds == 0, "a previous channel delay cannot leak into an unconfigured channel")
        station.setAudioDelay(-0.2)
        live.adjusted(-0.2, session: "station B", load: station.activeLoadToken, overSaved: false, live: true)
        station.open(delay: 0)
        tune("station C", saved: nil)
        precondition(station.seconds == -0.2, "a manual adjustment follows an untuned channel in this sitting")
        station.open(delay: 0.3)
        live.stationOwnsDelay(station.activeLoadToken!, corrected: true)
        station.open(delay: nil)
        tune("station E", saved: nil)
        precondition(station.seconds == -0.2, "a station preset must not overwrite the temporary adjustment")
        station.open(delay: nil)
        tune("station F", saved: 0)
        precondition(station.seconds == 0, "a calibrated output takes priority on the next channel")
        print("PASS channel, temporary, saved output and untuned live timing")
        let late = PlayerAudioDelaySession()
        player.track = nil
        precondition(!late.canRecall(file, player: player, now: 10))
        player.track = 1
        precondition(!late.canRecall(file, player: player, now: 10.5))
        precondition(late.canRecall(file, player: player, now: 11))
        late.observeOutput("before activation")
        precondition(late.opening(0.5, session: episode) == 0.5)
        late.observeOutput("actual output")
        precondition(late.opening(-0.2, session: episode) == -0.2, "use the route at engine admission")
        late.recall(-0.2, session: episode, load: file, player: player, viewer: viewer, core: core, revision: 1)
        precondition(!late.canRecall(file, player: player, now: 12) && player.seconds == -0.2)
        late.adjusted(0.3, session: episode, load: file, overSaved: true)
        let nextLoad = PlayerLoadToken()
        player.activeLoadToken = nextLoad
        late.recall(-0.2, session: episode, load: nextLoad, player: player, viewer: viewer, core: core, revision: 1)
        precondition(player.seconds == 0.3 && !late.needsRecall(nextLoad))
        print("PASS delay at opening, retry, next, cancellation, restoring defaults and speaker changes without a new load")
        #if VORTX_AETHER_ENGINE
        let bridge = AetherEngineController()
        let handoff = AetherEngineController()
        late.recall(-0.2, session: episode, load: handoff.activeLoadToken!, player: handoff, viewer: viewer, core: core, revision: 1)
        precondition(handoff.writes == [0.3], "an engine change stays on this episode")
        let adjustment = PlayerAudioDelayControl(player: handoff, viewer: viewer, revision: 1)!
        precondition(adjustment.supports(-2.0) && !adjustment.supports(-2.1))
        func playAether(_ offset: Double, session: String = "aether") {
            sound.recall(offset, session: session, load: bridge.activeLoadToken!, player: bridge,
                         viewer: viewer, core: core, revision: 4)
        }
        bridge.ready = false
        playAether(-0.3)
        precondition(bridge.writes.isEmpty && sound.needsRecall(bridge.activeLoadToken!))
        bridge.ready = true
        playAether(-0.3)
        playAether(-0.3)
        precondition(bridge.writes == [-0.3] && !sound.needsRecall(bridge.activeLoadToken!))
        bridge.activeLoadToken = PlayerLoadToken()
        bridge.player?.requestedAudioDelaySeconds = 0
        playAether(2.1, session: "too large")
        precondition(bridge.writes == [-0.3] && !sound.needsRecall(bridge.activeLoadToken!))
        bridge.activeLoadToken = PlayerLoadToken()
        playAether(2)
        precondition(bridge.writes == [-0.3, 2])
        print("PASS  Aether late track, exact signed request, duplicate and unsupported offsets")
        #endif
    }
}

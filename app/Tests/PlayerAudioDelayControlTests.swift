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
    var writes = [Double]()

    func audioDelayReading(for load: PlayerLoadToken) -> (entry: Int64, track: Int, seconds: Double)? {
        guard activeLoadToken == load, let track else { return nil }
        return (entry, track, seconds)
    }

    func setAudioDelay(_ seconds: Double) {
        writes.append(seconds)
        self.seconds = seconds
    }
}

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
            print("PASS same-source audio recovery in", path)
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
        let firstFrame = row()!
        precondition(firstFrame.requestedSeconds(.earlier) == -0.1 && firstFrame.requestedSeconds(.reset) == 0)
        precondition(!firstFrame.restore(-0.4, player: player, viewer: viewer, core: core, revision: 1, current: { false }))
        precondition(!firstFrame.restore(.nan, player: player, viewer: viewer, core: core, revision: 1, current: { true }))
        precondition(!firstFrame.restore(-0.4, player: player, viewer: viewer, core: core, revision: 2, current: { true }))
        precondition(firstFrame.restore(-0.4, player: player, viewer: viewer, core: core, revision: 1, current: { true }))
        precondition(!firstFrame.restore(0.5, player: player, viewer: viewer, core: core, revision: 1, current: { true }))
        precondition(player.writes == [0.7, 0.6, 0, -0.4])
        print("PASS live sync recall checks session, finite offset, revision and current readback")
    }
}

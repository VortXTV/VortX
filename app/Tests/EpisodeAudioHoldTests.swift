import Foundation

typealias PlayerLoadToken = Int

@MainActor protocol PlayerEngine: AnyObject {
    var activeLoadToken: PlayerLoadToken? { get }
    var replayMute: Bool? { get }
    func setMuted(_ muted: Bool)
}

@MainActor private final class TestPlayer: PlayerEngine {
    var activeLoadToken: Int? = 1
    var replayMute: Bool? = false
    var writes: [Bool] = []
    func setMuted(_ muted: Bool) {
        writes.append(muted)
        replayMute = muted
    }
}

@main enum EpisodeAudioHoldTests {
    @MainActor static func main() {
        let hold = EpisodeAudioHold()
        let engine = TestPlayer()
        hold.begin(engine, loadToken: 2)
        precondition(engine.writes.isEmpty)
        hold.begin(engine, loadToken: 1)
        hold.begin(engine, loadToken: 1)
        precondition(engine.writes == [true], "a provisional file stays silent through repeated callbacks")
        hold.finish()
        hold.finish()
        precondition(engine.writes == [true, false], "release exactly once on the admitted file")

        for unknown in [true, nil] as [Bool?] {
            engine.writes = []
            engine.replayMute = unknown
            hold.begin(engine, loadToken: 1)
            hold.finish()
            precondition(engine.writes.isEmpty, "never override unknown or previously muted output")
        }
        engine.replayMute = false
        hold.begin(engine, loadToken: 1)
        hold.viewerChangedMute()
        engine.setMuted(false)
        hold.begin(engine, loadToken: 1)
        hold.finish()
        precondition(engine.writes == [true, false], "a manual override during the wait wins")

        engine.writes = []
        hold.begin(engine, loadToken: 1)
        engine.activeLoadToken = 2
        hold.finish()
        precondition(engine.writes == [true, false], "an internal reload must not inherit temporary mute")
        engine.writes = []
        hold.begin(engine, loadToken: 2)
        hold.viewerChangedMute()
        engine.activeLoadToken = 3
        hold.finish()
        precondition(engine.writes == [true], "an explicit mute also wins across an internal reload")
        let next = TestPlayer()
        hold.begin(next, loadToken: 1)
        hold.viewerChangedMute()
        hold.finish()
        precondition(next.writes == [true], "a viewer mute survives admission")
        for path in ["app/SourcesTV/TVPlayerView.swift", "app/Sources/PlayerScreen.swift"] {
            let shell = try! String(contentsOfFile: path, encoding: .utf8)
            let retire = shell.components(separatedBy: "private func retireSceneCare() {")[1]
                .components(separatedBy: "\n    }")[0]
            precondition(!retire.contains("incomingAudioHold"),
                         "changing the first-frame cover must not release the incoming audio hold")
            let start = shell.components(separatedBy: "private func loadIntoPlayer(")[1]
                .components(separatedBy: "\n    }")[0]
            precondition(start.range(of: "incomingAudioHold.finish()")!.upperBound <
                         start.range(of: "incomingAudioHold.begin(player, loadToken: issuedToken)")!.lowerBound,
                         "retire the previous load before starting the new hold")
            let admission = shell.components(separatedBy: "private func admitIncomingEpisodeAudio(")[1]
                .components(separatedBy: "\n    }")[0]
            let successful = admission.components(separatedBy: "return true").dropLast()
            precondition(successful.count == 3 && successful.allSatisfy {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("incomingAudioHold.finish()")
            }, "every successful path releases the provisional mute, including a new viewer pick")
            let commit = shell.components(separatedBy: "private func commitPendingAdvanceOnFirstFrame(")[1]
                .components(separatedBy: "pendingAdvance = nil")[0]
            precondition(commit.contains("incomingAudioHold.finish()"), "committing an episode never keeps provisional mute")
            let tv = path.contains("TVPlayerView")
            precondition(start.contains("incomingPickWasExplicit ?? currentPickWasExplicit") &&
                         shell.contains("incomingPickWasExplicit: " + (tv ? "userInitiated," : "explicitPick,")) &&
                         (!tv || shell.components(separatedBy: "incomingPickWasExplicit: false,").count == 3),
                         "a viewer pick and a fresh episode each use the incoming source's intent")
            for scope in shell.components(separatedBy: "coordinator.player?.invalidateLoadToken()").dropLast() {
                precondition(scope.suffix(140).contains("incomingAudioHold.finish()"),
                             "a rejected or cancelled episode must release its provisional mute")
            }
        }
        print("PASS temporary audio hold, user override, engine reload and both player lifecycles")
    }
}

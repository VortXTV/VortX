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
        precondition(engine.writes == [true], "late cleanup cannot unmute another load")
        let next = TestPlayer()
        hold.begin(next, loadToken: 1)
        hold.viewerChangedMute()
        hold.finish()
        precondition(next.writes == [true], "a viewer mute survives admission")
        print("PASS temporary audio hold, user override, unknown mute and retired decoder")
    }
}

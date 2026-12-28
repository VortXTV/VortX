import Foundation

// RAM-only stand-ins for the current player, its revocable load and the viewer's preferences.
struct PlayerLoadToken: Equatable { let value = UUID() }
struct PlaybackMutationTarget: Equatable { var value = 1 }
enum SubtitlePoolClient {
    final class ContributionLoad {
        let token = PlayerLoadToken()
        var isCurrent = true
    }
}
struct SeriesSubtitleChoice {
    enum Kind { case embedded, addon, community }
    let kind: Kind?
    let language: String?
    let forced, enabled: Bool
    let forcedInstallation: String?
    var variant: String? = nil
}
struct TrackPreferences {
    enum Policy { case always, forced, off }
    static let current = Self()
    static let subtitlesOnlyPreferred = false
    var forcedPolicy = Policy.off
    var audioLanguages = ["en"]
    var subtitleLanguages = ["fr", "en"]
    var rejectTerms = ["commentary"]
    var hearing: TrackHearingPreference = .auto
    var originalAudio = false
}

@MainActor protocol PlayerEngine: AnyObject {
    var activeLoadToken: PlayerLoadToken? { get }
    var replayEligible: Bool { get }
    func permitsReplay(from start: Double, through end: Double) -> Bool
    func captureSubtitleContributionLoad(for token: PlayerLoadToken) -> SubtitlePoolClient.ContributionLoad?
    var replaySubtitleRevision: UInt64? { get }
    var replayPrimaryID: Int { get }
    var secondarySubtitleID: Int { get }
    var hiddenPrimarySubtitleID: Int { get }
    func tracks(ofType type: String) -> [MPVTrack]
    func canUseReplaySubtitle(_ id: Int) -> Bool
    func setReplaySubtitle(_ id: Int)
    func restoreReplaySubtitle(hidden: Int)
    func canStepReplayFrame(_ direction: Int) -> Bool
    func stepReplayFrame(_ direction: Int) -> Bool
}

@MainActor final class TestPlayer: PlayerEngine {
    var lifetime = SubtitlePoolClient.ContributionLoad()
    var activeLoadToken: PlayerLoadToken? { lifetime.token }
    var replayEligible = true
    var windows: [Range<Double>] = [0..<300]
    func permitsReplay(from start: Double, through end: Double) -> Bool {
        windows.contains { $0.contains(start) && $0.contains(end) }
    }
    func captureSubtitleContributionLoad(for token: PlayerLoadToken) -> SubtitlePoolClient.ContributionLoad? {
        token == lifetime.token && lifetime.isCurrent ? lifetime : nil
    }
    var replaySubtitleRevision: UInt64? = 0
    var replayPrimaryID = -1
    var secondarySubtitleID = -1
    var hiddenPrimarySubtitleID = -1
    var delayed = false
    var subtitleWrites: [Int] = []
    var steps: [Int] = []
    var stepDirections: Set<Int> = []
    var blocked: Set<Int> = []
    var inventory = [
        MPVTrack(id: 1, type: "sub", title: "English", lang: "eng", selected: false),
        MPVTrack(id: 2, type: "sub", title: "Commentary", lang: "fr", selected: false),
        MPVTrack(id: 3, type: "sub", title: "French", lang: "fra", selected: false),
        MPVTrack(id: 4, type: "sub", title: "French", lang: "fr", selected: false, unavailableReason: "Image")
    ]
    func tracks(ofType type: String) -> [MPVTrack] {
        precondition(type == "sub")
        return inventory.map { .init(id: $0.id, type: type, title: $0.title, lang: $0.lang,
            selected: replayPrimaryID == $0.id || secondarySubtitleID == $0.id,
            forced: $0.forced, unavailableReason: $0.unavailableReason) }
    }
    func canUseReplaySubtitle(_ id: Int) -> Bool { !blocked.contains(id) }
    func setReplaySubtitle(_ id: Int) {
        subtitleWrites.append(id)
        replaySubtitleRevision? += 1
        if !delayed { replayPrimaryID = id; hiddenPrimarySubtitleID = -1 }
    }
    func restoreReplaySubtitle(hidden: Int) {
        setReplaySubtitle(-1)
        if !delayed { hiddenPrimarySubtitleID = hidden }
    }
    func canStepReplayFrame(_ direction: Int) -> Bool { stepDirections.contains(direction) }
    func stepReplayFrame(_ direction: Int) -> Bool {
        guard canStepReplayFrame(direction) else { return false }
        steps.append(direction)
        return true
    }
}

@main @MainActor enum PlayerReplayToolsTests {
    typealias Replay = PlayerReplayTools
    static var checks = 0
    static func check(_ ok: Bool, _ message: String) {
        if !ok { print("FAIL \(message)"); exit(1) }
        checks += 1
    }

    static func main() {
        let replay = Replay()
        let player = TestPlayer()
        func sample(_ seconds: Double, paused: Bool = false, duration: Double = 300, source: Int = 0,
                    viewer: Int = 1, live: Bool = false, trailer: Bool = false, shared: Bool = false,
                    upNext: Bool = false, mute: Bool? = false, ready: Bool = true,
                    busy: Bool = false, session: String = "one") -> Replay.Input? {
            Replay.Input(player: player, viewer: .init(value: viewer), session: session, source: source, episode: 0,
                         position: seconds, duration: duration, paused: paused, live: live, trailer: trailer,
                         shared: shared, upNext: upNext, mute: mute, captionsReady: ready, busy: busy)
        }
        func act(_ action: Replay.Action, _ input: Replay.Input?, now: Double = 0) -> Double? {
            replay.perform(action, shown: input!, current: input, now: now)
        }
        func tick(_ seconds: Double, _ now: Double, settled: Bool = true, paused: Bool = false) -> Double? {
            replay.tick(sample(seconds, paused: paused), settled: settled, now: now)
        }
        func has(_ action: Replay.Action, _ input: Replay.Input?) -> Bool {
            replay.items(input).contains { $0.action == action }
        }

        check(sample(.nan) == nil && sample(-1) == nil && sample(2, duration: 0) == nil &&
              sample(301) == nil && sample(3, duration: .infinity) == nil, "invalid media clock")
        check(sample(2, live: true) == nil && sample(2, trailer: true) == nil &&
              sample(2, shared: true) == nil, "no live, trailers or shared sessions")
        player.replayEligible = false
        check(sample(2) == nil, "unseekable media and interstitials hide replay")
        player.replayEligible = true
        player.windows = []
        check(sample(30) == nil, "finite duration without a seekable range is unavailable")
        player.windows = [25..<60]
        check(!has(.subtitles, sample(32)), "a rewind cannot cross the current seekable window")
        check(act(.subtitles, sample(32)) == nil && player.subtitleWrites.isEmpty && !replay.isActive,
              "an unavailable rewind cannot change tracks or start a jump")
        _ = tick(32, 20)
        check(!replay.items(sample(32)).contains { $0.label == String(localized: "Replay stopped because the seek did not finish") },
              "refused rewinds leave no seek timer")
        player.replayPrimaryID = 1
        check(act(.subtitles, sample(32)) == nil && player.replayPrimaryID == 1 && player.subtitleWrites.isEmpty,
              "an unavailable rewind preserves explicit captions")
        player.replayPrimaryID = -1
        player.windows = [0..<12, 18..<60]
        _ = act(.start, sample(10))
        check(act(.end, sample(20)) == nil && replay.end == nil, "two valid endpoints with a gap cannot repeat")
        player.windows = [0..<60]
        _ = act(.start, sample(10))
        check(act(.end, sample(20)) == 10, "a single seekable range admits the loop")
        _ = tick(10, 1)
        player.windows = [0..<12, 18..<60]
        check(tick(20.1, 5) == nil && !replay.isActive, "a newly split range retires an automatic repeat")
        player.windows = [0..<300]
        let first = sample(15)!
        for replacement in [sample(30, source: 1), sample(30, viewer: 2), sample(30, session: "two"), nil] {
            _ = replay.perform(.start, shown: first, current: replacement, now: 0)
            check(!replay.isActive, "a stale row cannot start a different session")
        }
        _ = act(.start, sample(10, busy: true))
        check(!replay.isActive, "scrubbing does not set A")
        _ = act(.start, sample(10))
        check(act(.end, sample(11.9)) == nil && replay.start == 10 && replay.end == nil, "minimum two seconds")
        replay.seek(to: 20)
        check(act(.end, sample(20)) == 10, "can seek to B and return to A")
        check(has(.clear, sample(20)), "clear offered")
        for n in 1...30 {
            check(tick(20.1, Double(n) / 100) == nil, "old samples cannot repeat a seek")
        }
        check(tick(10, 1, settled: false) == nil && tick(20, 2) == nil, "target echoes cannot rearm")
        check(tick(10.2, 3) == nil && tick(20, 3.02) == nil, "late boundary echo cannot loop again")
        check(tick(20.1, 4, paused: true) == nil &&
              tick(20.1, 5) == 10, "one seek on a settled crossing, never while paused")
        check(tick(20.5, 30) == nil && replay.end == nil, "failed jump retires the loop")
        _ = act(.start, sample(80))
        _ = act(.end, sample(90))
        check(tick(0, 1) == nil && tick(90, 2) == nil, "a stale zero cannot rearm a seek")
        replay.cancel()
        _ = act(.start, sample(4))
        _ = act(.end, sample(6, paused: true))
        replay.seek(to: 5)
        check(replay.end == 6, "manual seek inside keeps loop")
        replay.seek(to: 6.8)
        check(!replay.isActive, "manual seek outside clears loop")
        _ = act(.start, sample(40))
        _ = act(.clear, sample(41))
        check(!replay.isActive, "clear works before B")
        _ = act(.start, sample(10))
        check(act(.end, sample(299)) == nil, "no boundary at EOF")
        _ = replay.tick(sample(281, upNext: true), settled: true, now: 5)
        check(!replay.isActive, "up next owns the end")
        _ = act(.start, sample(80))
        _ = replay.tick(nil, settled: true, now: 6)
        check(!replay.isActive, "lost authority cancels")

        check(!has(.nextFrame, sample(50, paused: true)), "unsupported frame action absent")
        player.stepDirections = [1]
        check(has(.nextFrame, sample(50, paused: true)) && !has(.previousFrame, sample(50, paused: true))
              && !has(.nextFrame, sample(50)), "only paused driver capabilities")
        check(!has(.nextFrame, sample(50, paused: true, busy: true)), "no step controls during scrubbing")
        _ = replay.perform(.nextFrame, shown: sample(50, paused: true)!, current: sample(50), now: 0)
        _ = act(.previousFrame, sample(50, paused: true))
        _ = act(.nextFrame, sample(50, paused: true))
        check(player.steps == [1], "no stale or unsupported frame dispatch")

        check(!has(.subtitles, sample(0)) && !has(.subtitles, sample(30, ready: false)), "no rewind at zero or mid-pick")
        check(!has(.onMute, sample(5, mute: nil)), "no mute switch without a real mute control")
        check(act(.subtitles, sample(8)) == 0 && player.subtitleWrites == [3], "clamp, prefer language, reject commentary")
        check(replay.ownsTemporarySubtitle(on: player), "temporary subtitle is never a continuity choice")
        _ = tick(8, 0.1)
        _ = tick(0, 1, settled: false)
        _ = tick(8, 1.1)
        check(player.replayPrimaryID == 3, "late clock and optimistic target do not release captions")
        _ = tick(0.25, 2, paused: true)
        _ = tick(0.25, 200, paused: true)
        check(player.replayPrimaryID == 3, "pause cannot consume a replay")
        _ = tick(8, 201)
        check(player.subtitleWrites == [3, -1] && !replay.isActive, "restore only after playback reaches origin")
        for origin in [40, 40.8] {
            _ = act(.start, sample(20))
            _ = act(.end, sample(40))
            _ = tick(20, 1)
            _ = tick(origin, 10, paused: true)
            check(act(.subtitles, sample(origin, paused: true), now: 11) == origin - 10 && replay.end == nil,
                  "rewinding from B or beyond retires the loop")
            _ = tick(origin - 10, 12, paused: true)
            check(tick(40.1, 15) == nil && tick(origin, 16) == nil && player.replayPrimaryID == -1,
                  "the old loop cannot strand a temporary track below its return point")
        }
        player.delayed = true
        _ = act(.subtitles, sample(50))
        player.replayPrimaryID = 3
        _ = tick(50, 30)
        check(replay.ownsTemporarySubtitle(on: player), "queued Off still protects a temporary row from continuity")
        check(act(.subtitles, sample(40)) == 30 && player.subtitleWrites.last == 3,
              "a second rewind after a queued Off renews the selection")
        _ = tick(30, 1)
        _ = tick(40, 2)
        player.replayPrimaryID = -1
        check(replay.ownsTemporarySubtitle(on: player), "stale menu inventories cannot leak through a settled Off")
        check(player.subtitleWrites.suffix(2) == [3, -1], "failed seek cancels even a queued selection")
        player.delayed = false
        _ = act(.subtitles, sample(50))
        _ = tick(40, 1)
        check(act(.subtitles, sample(41), now: 2) == 31, "overlapping rewind")
        _ = tick(31, 3)
        _ = tick(41, 5)
        check(player.replayPrimaryID == 3, "overlap retains original return point")
        _ = tick(50, 9)
        check(player.replayPrimaryID == -1, "last overlapping rewind releases")
        player.replayPrimaryID = 1
        let before = player.subtitleWrites
        check(act(.subtitles, sample(25)) == 15, "active subtitles still allow replay")
        _ = tick(15, 2)
        _ = tick(25, 9)
        check(before == player.subtitleWrites, "explicit subtitles preserved")
        player.replayPrimaryID = -1
        _ = act(.subtitles, sample(25))
        player.setReplaySubtitle(3)
        _ = tick(15, 2)
        _ = tick(25, 9)
        check(player.replayPrimaryID == 3 && !replay.ownsTemporarySubtitle(on: player), "same track repick wins")
        player.replayPrimaryID = -1
        _ = act(.subtitles, sample(25))
        player.replayPrimaryID = 1
        replay.cancel()
        check(player.replayPrimaryID == 1, "other selected track wins")
        player.replayPrimaryID = -1
        _ = act(.subtitles, sample(25))
        replay.seek(to: 100)
        check(player.replayPrimaryID == -1, "manual seek cancels replay")
        player.hiddenPrimarySubtitleID = 1
        _ = act(.subtitles, sample(15))
        _ = tick(5, 1)
        _ = tick(15, 2)
        check(player.hiddenPrimarySubtitleID == 1 && player.replayPrimaryID == -1, "restore held track")
        _ = act(.onMute, sample(15))
        check(replay.items(sample(15)).first { $0.action == .onMute }?.detail == String(localized: "On"),
              "VoiceOver receives mute state")
        check(player.replayPrimaryID == -1, "opt-in waits for mute")
        replay.muteChanged(sample(15, mute: true))
        check(player.replayPrimaryID == 3, "mute reveals a local track")
        _ = act(.subtitles, sample(15, mute: true))
        replay.muteChanged(sample(7))
        check(player.replayPrimaryID == 3, "unmute cannot shorten explicit replay")
        _ = tick(5, 1)
        _ = tick(15, 2)
        check(player.replayPrimaryID == -1, "both caption reasons must finish")
        replay.muteChanged(sample(17, mute: true))
        replay.subtitleChoiceChanged()
        check(player.replayPrimaryID == -1, "explicit Off wins")
        replay.muteChanged(sample(18, mute: true))
        check(player.replayPrimaryID == -1, "no re-enable in the same mute")
        replay.muteChanged(sample(19))
        replay.muteChanged(sample(20, mute: true))
        check(player.replayPrimaryID == 3, "next mute is independent")
        replay.muteChanged(sample(21))
        check(player.replayPrimaryID == -1, "unmute restores")
        _ = replay.tick(sample(22, mute: true, busy: true), settled: false, now: 3)
        check(player.replayPrimaryID == -1, "do not change a stream mid-seek")
        _ = replay.tick(sample(23, mute: true), settled: true, now: 4)
        check(player.replayPrimaryID == 3, "a delayed driver mute applies on a settled clock")
        _ = replay.tick(sample(24, mute: false), settled: true, now: 5)
        check(player.replayPrimaryID == -1, "a delayed unmute releases the temporary track")
        _ = act(.subtitles, sample(25))
        player.lifetime.isCurrent = false
        player.lifetime = .init()
        let writes = player.subtitleWrites
        _ = tick(25, 20)
        check(player.subtitleWrites == writes && !replay.isActive, "retired mount cannot affect a successor")
        player.replayPrimaryID = -1
        player.secondarySubtitleID = 3
        let count = player.subtitleWrites.count
        check(act(.subtitles, sample(17)) == 7 && player.subtitleWrites.count == count,
              "secondary-only captions are never promoted")
        player.secondarySubtitleID = -1
        _ = act(.subtitles, sample(15, paused: true))
        _ = replay.tick(sample(5, paused: true), settled: true, now: 1)
        _ = replay.tick(nil, settled: false, now: 2)
        check(player.replayPrimaryID == -1 && !replay.isActive, "loss of a viewer grant while paused restores Off")
        player.blocked = [1, 3]
        check(!has(.subtitles, sample(15)) && !has(.onMute, sample(15)), "no eligible tracks")
        check(act(.subtitles, sample(15)) == nil, "no uncaptioned seek when unavailable")
        print("PASS \(checks) Apple replay checks")
    }
}

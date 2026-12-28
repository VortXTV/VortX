import Foundation

// RAM-only player and presentation. A replaced load can keep the same controller object.
@MainActor final class SubtitleOverlayView {
    var render: ((NSAttributedString) -> NSAttributedString)?
    func setSceneFilter(_ next: ((NSAttributedString) -> NSAttributedString)?) { render = next }
    var cue: String { render?(NSAttributedString(string: "Cat")).string ?? "Cat" }
}

@MainActor final class PlayerEngine {
    var token = UUID()
    var replayMute: Bool? = false
    var requests: [Bool] = []
    var acceptsMute = true
    var sceneCareCanMute = true
    let sceneCareOverlay: SubtitleOverlayView? = SubtitleOverlayView()
    func setMuted(_ muted: Bool) { requests.append(muted); if acceptsMute { replayMute = muted } }
    func permitsReplay(from start: Double, through end: Double) -> Bool { end < 80 }
}

enum PlayerReplayTools {
    @MainActor struct Input {
        weak var player: PlayerEngine?
        let token: UUID
        var position: Double
        var duration = 100.0
        var paused = false, busy = false, upNext = false
        var current: Bool { player?.token == token }
        func matches(_ other: Self?) -> Bool { current && other?.token == token && player === other?.player }
    }
}

@MainActor struct SceneCareAccess {
    let store: SceneCareStore
    let epoch: UUID
    static var active = UUID()
    var current: Bool { epoch == Self.active }
    func matches(_ other: Self) -> Bool { epoch == other.epoch && current }
    static func locally(_ work: @escaping @MainActor () -> Void) { work() }
}

@main @MainActor enum PlayerSceneCareSessionTests {
    static func main() {
        var checks = 0
        func check(_ pass: Bool, _ label: String) {
            if !pass { print("FAIL " + label); exit(1) }
            checks += 1
        }
        let path = ProcessInfo.processInfo.environment["SCENE_CARE_FIXTURE"]!
        precondition(path.hasPrefix("/") && path.hasSuffix("/scene-care-defaults"))
        let defaults = UserDefaults(suiteName: path)!
        let store = SceneCareStore(profile: UUID(), stamp: "viewer", defaults: defaults)
        defer { defaults.removeObject(forKey: store.key) }
        let title = SceneCareTitle(type: "movie", library: "movie1", video: "movie1", season: nil, episode: nil,
                                   release: "cut", duration: 100)!
        let second = SceneCareTitle(type: "movie", library: "movie2", video: "movie2", season: nil, episode: nil,
                                    release: "cut", duration: 100)!
        let p = PlayerEngine(), care = PlayerSceneCare()
        func input(_ t: Double, _ key: SceneCareTitle = title) -> PlayerSceneCare.Input {
            .init(playback: .init(player: p, token: p.token, position: t), title: key,
                  access: .init(store: store, epoch: SceneCareAccess.active))
        }
        @discardableResult func tick(_ t: Double, _ key: SceneCareTitle = title, blocked: Bool = false, menu: Bool = false) -> Double? {
            care.tick(input(t, key), settled: true, blocked: blocked, menuOpen: menu, timeline: .init(segments: [], protectedUntil: 0), pending: false)
        }
        var settings = SceneCareSettings()
        settings.enabled = true
        settings.maskWords = true
        settings.addWord("cat")
        settings.put(.init(start: 10, end: 20, action: .mute), duration: 100)
        settings.put(.init(start: 30, end: 45, action: .skip), duration: 100)
        settings.put(.init(start: 70, end: 82, action: .skip), duration: 100)
        tick(12)
        check(p.requests.isEmpty && p.sceneCareOverlay?.cue == "Cat", "inert on first play")
        let editor = care.editor(input(1))!
        check(care.save(editor, settings: settings, current: input(1)), "explicit local edit")
        check(!care.save(editor, settings: SceneCareSettings(), current: input(1)), "reject stale panel")
        tick(11); tick(15)
        check(p.requests == [true] && p.sceneCareOverlay?.cue == "•••", "mute once and mask")
        tick(20); tick(21)
        check(p.requests == [true, false], "restore once")
        tick(11); tick(14, menu: true)
        check(care.muted && p.replayMute == true, "opening a menu does not release a scene mute")
        tick(20, menu: true)
        check(!care.muted && p.replayMute == false, "scene exit restores audio while menu remains open")
        tick(12, menu: true)
        care.userChangedAudio()
        tick(13, menu: true); tick(14)
        check(!care.muted && p.replayMute == false, "menu unmute survives menu dismissal")
        check(tick(32, menu: true) == nil && tick(33) == 45, "menu defers automatic seek")
        func addCaptionWord(_ word: String, at time: Double) {
            let edit = care.editor(input(time))!
            settings.addWord(word)
            check(care.save(edit, settings: settings, current: input(time)), "save caption edit while playing")
        }
        tick(24); tick(11)
        care.userChangedAudio()
        addCaptionWord("red", at: 12)
        tick(13)
        check(!care.muted && p.replayMute == false, "caption edit cannot undo a manual unmute")
        tick(23); tick(12)
        addCaptionWord("white", at: 13)
        check(care.muted && p.replayMute == true, "caption edit keeps ongoing mute")
        let changing = care.editor(input(13))!
        let original = settings
        settings.enabled = false
        check(care.save(changing, settings: settings, current: input(13)) && !care.muted && p.replayMute == false,
              "disabling scene actions releases mute right away")
        settings = original
        check(care.save(care.editor(input(21))!, settings: settings, current: input(21)), "re-enable after scene exit")
        tick(21)
        care.seek(to: 31)
        addCaptionWord("blue", at: 31)
        check(tick(32) == nil, "caption edit preserves manually selected scene")
        p.requests.removeAll()
        p.replayMute = true
        tick(12); tick(21)
        check(p.requests.isEmpty, "retain existing mute")
        p.replayMute = false
        tick(12)
        care.userChangedAudio()
        tick(13); tick(14)
        check(p.requests.suffix(2) == [true, false] && p.replayMute == false, "manual volume overrides")
        tick(23); tick(12)
        p.replayMute = false
        tick(14); tick(15)
        check(p.replayMute == false, "external unmute wins")
        tick(23); tick(12)
        care.seek(to: 12)
        tick(12)
        check(p.replayMute == false, "seek relinquishes mute")
        tick(23); tick(12)
        tick(12, blocked: true)
        check(p.replayMute == false, "other controller takes priority")
        tick(23); tick(12)
        tick(12, second)
        check(p.replayMute == false && p.sceneCareOverlay?.cue == "Cat", "no cross-title carry")
        check(tick(31) == 45 && tick(32) == nil, "exact single seek")
        check(tick(71) == nil, "driver rejects unavailable jump")
        tick(12)
        let previous = care.editor(input(12))!
        SceneCareAccess.active = UUID()
        check(!care.save(previous, settings: SceneCareSettings(), current: input(1)), "replaced viewer cannot save")
        care.retire()
        check(p.replayMute == false && p.sceneCareOverlay?.cue == "Cat", "cancel releases only owned state")
        let before = p.requests.count
        p.acceptsMute = false
        tick(12); tick(14); tick(21)
        check(p.requests.count == before + 1 && p.replayMute == false, "failed mute never unmuted or retried")
        p.acceptsMute = true
        p.sceneCareCanMute = false
        tick(15); tick(25)
        check(p.requests.count == before + 1, "no change to user boost")
        p.sceneCareCanMute = true
        tick(11)
        let stale = care.editor(input(11))!
        p.token = UUID()
        let writes = p.requests
        care.retire()
        check(p.requests == writes, "revoked mount cannot unmute another load")
        check(!care.save(stale, settings: SceneCareSettings(), current: input(11)), "revoked editor")
        check(store.read(title) == settings, "stale actions and ordinary playback never persist changes")
        print("PASS \(checks) scene session checks")
    }
}

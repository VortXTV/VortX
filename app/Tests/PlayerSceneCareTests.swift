import Foundation

@main enum PlayerSceneCareTests {
    @MainActor static func main() throws {
        var count = 0
        func check(_ test: Bool, _ label: String) {
            if !test { print("FAIL " + label); exit(1) }
            count += 1
        }
        typealias Rules = SceneCareSettings
        typealias Span = Rules.Span
        let warn = Span(start: 10, end: 16, action: .warn)
        let mute = Span(start: 16, end: 22, action: .mute)
        let jump = Span(start: 30, end: 50, action: .skip)
        var rules = Rules()
        check(!rules.enabled && !rules.maskWords, "nothing enabled by default")
        check(rules.put(jump, duration: 100), "add a skip")
        check(rules.put(warn, duration: 100), "insert earlier warning")
        check(rules.put(mute, duration: 100), "adjoining spans")
        check(rules.spans == [warn, mute, jump], "sort ascending")
        for (start, end) in [(-1, 1), (0, 0), (1, 0), (85, 101), (15, 19), (23, 31), (90, 99)] {
            check(!rules.put(.init(start: start, end: end, action: .skip), duration: 100), "reject bad skip")
        }
        check(!rules.put(.init(start: Int.max, end: Int.min, action: .warn), duration: 100), "reject integer extremes")
        check(!rules.put(.init(start: 5, end: 6, action: .warn), duration: .nan), "finite range")
        var changed = rules
        var moved = mute
        moved.end = 31
        check(!changed.put(moved, duration: 100) && changed == rules, "failed edit keeps original")
        moved.end = 25
        check(changed.put(moved, duration: 100) && changed.spans == [warn, moved, jump], "edit by stable identity")
        var draft = SceneCareDraft(settings: changed)
        draft.remove(moved)
        check(draft.settings.spans == [warn, jump], "remove")
        draft.undo()
        check(draft.settings == changed && !draft.canUndo, "restore")
        check(Rules.seconds("1:02:03") == 3723 && Rules.seconds("02:03") == 123 && Rules.seconds("90") == 90, "time formats")
        for raw in ["", "99:60", ":12", "-5", "1.2", "1:2:3:4", "9:99:00", "18446744073709551616"] {
            check(Rules.seconds(raw) == nil, "reject malformed clock")
        }

        check(rules.addWord("  CAFE\u{301}  "), "canonically equivalent")
        check(!rules.addWord("café") && !rules.addWord("two words"), "unique words only")
        check(!rules.addWord(".*") && !rules.addWord(String(repeating: "a", count: 1000)), "bounded literal words")
        check(rules.addWord("cat") && rules.addWord("isn't"), "word and contraction")
        check(rules.captionMask.display("Cat") == "Cat", "mask separate opt-in")
        rules.maskWords = true
        let mask = rules.captionMask
        check(mask.display("Cat, cat! bobcat cats cat_1") == "•••, •••! bobcat cats cat_1", "case-insensitive exact words")
        check(mask.display("café\n😺 ISN’T") == "•••\n😺 •••", "normalization and punctuation")
        let attributed = NSMutableAttributedString(string: "pré cat café")
        let attribute = NSAttributedString.Key("synthetic-emphasis")
        attributed.addAttribute(attribute, value: "test", range: NSRange(location: 0, length: 6))
        let result = mask.display(attributed)
        check(result.string == "pré ••• •••" && attributed.string == "pré cat café", "styled run boundaries, source preserved")
        check(result.attribute(attribute, at: 0, effectiveRange: nil) as? String == "test", "retain surrounding style")
        draft = SceneCareDraft(settings: rules)
        draft.removeWord("cat")
        check(draft.settings.captionMask.display("cat") == "cat", "remove word")
        draft.undo()
        check(draft.settings == rules, "undo word deletion")

        let empty = SkipTimeline(segments: [], protectedUntil: 0)
        let story = SegmentResolver.timeline([.story(start: 40, end: 55, source: .chapter)], duration: 100)
        let lateStory = SegmentResolver.timeline([.story(start: 70, end: 90, source: .chapter)], duration: 100)
        let intro = SkipTimeline(segments: [.init(kind: .intro, start: 45, end: 65)], protectedUntil: 0)
        let credits = SkipTimeline(segments: [.init(kind: .credits, start: 50, end: 100)], protectedUntil: 0)
        var clock = SceneCareClock()
        func tick(_ t: Double, _ timeline: SkipTimeline = empty, blocked: Bool = false, pending: Bool = false,
                  paused: Bool = false, settled: Bool = true, seekable: Bool = true) -> SceneCareClock.Effect {
            clock.advance(rules, at: t, duration: 100, settled: settled, paused: paused,
                          blocked: blocked, timeline: timeline, pending: pending, canSeek: { _ in seekable })
        }
        check(tick(17) == .none && tick(32) == .none, "disabled")
        rules.enabled = true
        check(tick(5) == .warning(.warn) && tick(15.99) == .warning(.warn), "warn before and through")
        check(tick(16) == .mute && tick(21.9) == .mute && tick(22) == .none, "half-open mute")
        check(tick(25) == .warning(.skip), "advance warning")
        check(tick(30) == .skip(50) && tick(31) == .none, "single skip even on failed landing")
        check(tick(50) == .none && tick(32) == .skip(50), "rearm after exit")
        clock.seek(to: 36, rules: rules)
        check(tick(37) == .none, "deliberate seek into span wins")
        clock.seek(to: 1, rules: rules)
        check(tick(30, story) == .warning(.warn), "do not cross protected scene")
        check(tick(30, intro) == .warning(.warn) && tick(30, credits) == .warning(.warn), "respect cues including landing")
        check(tick(30, pending: true) == .warning(.warn), "unresolved timeline")
        check(tick(30, blocked: true) == .none && tick(31, paused: true) == .none, "defer to repeat and pause")
        check(tick(30, settled: false) == .none && tick(.nan) == .none, "no speculative samples")
        check(tick(30, seekable: false) == .warning(.warn), "unseekable")
        check(tick(30, lateStory) == .skip(50), "unrelated later scene")
        clock.seek(to: 17, rules: rules)
        check(tick(17) == .none, "manual seek honours explicit playback")
        _ = tick(24)
        check(tick(17) == .mute, "re-enter after leaving")
        clock.override(rules, at: 17)
        check(tick(20) == .none, "manual unmute wins until exit")

        func title(_ video: String = "episode-a", release: String = "cut-b", season: Int? = 1,
                   duration: Double = 100) -> SceneCareTitle? {
            SceneCareTitle(type: "series", library: "synthetic", video: video, season: season, episode: 3,
                           release: release, duration: duration)
        }
        let key = title()!
        check(key != title("episode-b") && key != title(release: "cut-c") && key != title(season: 2), "episode and release scopes")
        check(key != title(duration: 101), "a different cut duration cannot inherit ranges")
        check(title("") == nil && title(release: "unknown") == nil && title(season: nil) == nil, "missing authority")
        check(title(duration: .infinity) == nil && title(duration: 0) == nil, "invalid runtime")
        let suite = ProcessInfo.processInfo.environment["SCENE_CARE_FIXTURE"]!
        precondition(suite.hasPrefix("/") && suite.hasSuffix("/scene-care-defaults"))
        let defaults = UserDefaults(suiteName: suite)!
        let profile = UUID(), other = UUID()
        let slot = SceneCareStore(profile: profile, stamp: "account-a", defaults: defaults)
        let second = SceneCareStore(profile: other, stamp: "account-a", defaults: defaults)
        let switched = SceneCareStore(profile: profile, stamp: "account-b", defaults: defaults)
        defer { defaults.removeObject(forKey: slot.key); defaults.removeObject(forKey: second.key) }
        check(slot.read(key) == Rules() && defaults.object(forKey: slot.key) == nil, "opening never writes")
        check(slot.write(rules, title: key, replacing: Rules()) && slot.read(key) == rules, "local round trip")
        check(!slot.write(Rules(), title: key, replacing: Rules()), "stale panel cannot overwrite")
        check(slot.read(title("episode-b")!) == Rules() && second.read(key) == Rules(), "title and profile isolation")
        check(switched.read(key) == nil && !switched.write(rules, title: key, replacing: Rules()), "wrong account")
        check(!String(decoding: defaults.data(forKey: slot.key)!, as: UTF8.self).contains("episode-a"), "no catalogue IDs")
        check(second.write(rules, title: key, replacing: Rules()), "another profile")
        SceneCareStore.reconcile(retaining: [profile], defaults: defaults)
        check(slot.read(key) == rules && second.read(key) == Rules(), "remote roster deletion")
        check(slot.write(Rules(), title: key, replacing: rules) && defaults.object(forKey: slot.key) == nil, "forget final title")
        defaults.set(Data("malformed".utf8), forKey: slot.key)
        check(slot.read(key) == nil, "corrupt data fails closed")
        print("PASS \(count) personal scene checks")
    }
}

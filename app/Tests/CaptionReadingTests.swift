import Foundation

@main struct CaptionReadingTests {
    @MainActor static func main() async throws {
        var count = 0
        func check(_ condition: Bool, _ message: String) {
            guard condition else { print("FAIL \(message)"); exit(1) }
            count += 1
        }

        let hello = CaptionReading.line("你好，世界！", language: "zh-Hans")
        check(hello?.pinyin == "nǐhǎo shìjiè", "tone-mark words")
        check(hello?.words.map(\.han) == ["你好", "世界"], "review words")
        check(hello?.partial == false, "punctuation is not a missing reading")
        check(CaptionReading.line("你好，Hello 123 你好", language: "und")?.pinyin == "nǐhǎo nǐhǎo", "unknown track with Han")
        check(CaptionReading.line("你好！你好！", language: "zh")?.words.count == 1, "stable unique review entries")
        check(CaptionReading.line("我在银行工作。", language: "cmn")?.pinyin.contains("yínháng") == true, "contextual bank")
        check(CaptionReading.line("音乐", language: "zho")?.pinyin == "yīnyuè", "contextual music")
        check(CaptionReading.line("音樂", language: "zh-TW")?.words.first?.han == "音樂", "preserve traditional glyphs")
        check(CaptionReading.line("銀行", language: "chi")?.pinyin == "yínháng", "traditional words")
        check(CaptionReading.line("绿茶", language: "zh")?.pinyin == "lǜchá", "standard umlaut")
        check(CaptionReading.line("你好\u{322af}", language: "zh")?.partial == true, "unreadable glyph visible as missing")
        for input in ["", "Hello", "🔥", "日本語かな", "한글中文", "中文ｶ", "中文ᄀ", "中文ﾡ", "\u{322af}", String(repeating: "字", count: 513)] {
            check(CaptionReading.line(input, language: "") == nil, "unsupported input")
        }
        for language in ["ja", "jpn", "ko-KR", "kor", "japanese", "korean", "en", "de", "fr"] {
            check(CaptionReading.line("日本", language: language) == nil, "known non-Chinese Asian caption")
        }
        for code in ["Chinese", "zh-TW", "zh_CN", "cmn-Hans", "chs", "cht", "zho", "unknown", "und", "Mandarin", "yue"] {
            check(CaptionReading.line("中文", language: code) != nil, "Chinese and unmarked aliases")
        }
        check(CaptionReading.line(nil, language: "zh") == nil, "image-only or blank")
        let profile = UUID()
        let suite = "CaptionReadingTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let slot = CaptionGlossary(key: "test." + profile.uuidString, owner: "first")
        let word = hello!.words[0]
        check(slot.words(in: defaults) == nil, "missing owner fails closed")
        defaults.set("first", forKey: DevicePlaybackMemory.ownerKey)
        check(slot.words(in: defaults) == [], "empty glossary")
        check(slot.set(word, saved: true, in: defaults) == [word], "explicit save")
        check(slot.set(word, saved: true, in: defaults) == [word], "idempotent")
        let data = defaults.data(forKey: slot.key)!
        check(!String(decoding: data, as: UTF8.self).contains("世界"), "the rest of the cue stays in memory")
        defaults.set("second", forKey: DevicePlaybackMemory.ownerKey)
        check(slot.words(in: defaults) == nil && slot.set(word, saved: false, in: defaults) == nil, "old action after sign-out")
        defaults.set("first", forKey: DevicePlaybackMemory.ownerKey)
        check(slot.set(word, saved: false, in: defaults) == [] && defaults.object(forKey: slot.key) == nil, "remove last word")
        check(slot.set(.init(han: "你好", pinyin: "unknown\ntext"), saved: true, in: defaults) == nil, "refuse malformed reading")
        defaults.set("wrong type", forKey: slot.key)
        check(slot.words(in: defaults) == nil && slot.set(word, saved: true, in: defaults) == nil, "wrong type fails closed")
        check(defaults.string(forKey: slot.key) == "wrong type", "do not overwrite invalid glossary")
        defaults.set(Data("invalid".utf8), forKey: slot.key)
        check(slot.words(in: defaults) == nil, "corrupt memory fails closed")

        let timeline = SubtitleCueRenderer.parse(text: """
        WEBVTT

        00:00:01.000 --> 00:00:02.000
        <b>First</b>

        00:00:04.000 --> 00:00:05.000
        Second
        """)
        let state = CaptionReadingPlayback()
        var calls = 0
        var primary: String? = "你好"
        func refresh(_ clock: Double, second: Bool = false) {
            state.refresh(clock: clock, language: "zh", hasNativeSecond: second) { calls += 1; return primary }
        }
        refresh(1)
        check(calls == 0 && state.pinyin == nil, "off avoids all caption reads")
        state.setPinyin(true)
        refresh(1)
        await state.work?.value
        check(state.pinyin == "nǐhǎo", "visible primary bound to pinyin")
        let same = state.work
        refresh(1.2)
        check(state.work == same, "steady cue avoids repeated transformation")
        state.use(timeline)
        refresh(1.2)
        check(state.companion == "First", "user-selected timed text")
        refresh(3)
        check(state.companion == nil, "gap")
        refresh(4)
        check(state.companion == "Second", "seek forward")
        refresh(1.5)
        check(state.companion == "First", "seek backward")
        state.adjust(tenths: 10)
        refresh(1.5)
        check(state.companion == nil && state.pinyin != nil, "independent companion delay")
        refresh(2.5)
        check(state.companion == "First", "positive shifts later")
        refresh(2.5, second: true)
        check(state.companion == nil && state.hasCompanion, "respect native second subtitle")
        check(state.pinyin == nil && state.enabled, "pinyin never obscures a native second subtitle")
        state.removeCompanion()
        refresh(2.5)
        check(!state.hasCompanion && state.companion == nil && state.delayTenths == 0, "clear file and timing")
        primary = nil
        refresh(2.6)
        check(state.pinyin == nil, "clear on subtitle off")
        primary = "世界"
        refresh(3)
        let stale = state.work
        state.setPinyin(false)
        await stale?.value
        check(state.pinyin == nil, "opt-out cancels pending conversion")
        state.setPinyin(true)
        state.use(timeline)
        refresh(4.1)
        let outgoing = state.work
        state.retire()
        await outgoing?.value
        check(!state.enabled && !state.hasCompanion && state.pinyin == nil && state.companion == nil, "episode boundary retires all text")
        print("PASS \(count) caption reading checks")
    }
}

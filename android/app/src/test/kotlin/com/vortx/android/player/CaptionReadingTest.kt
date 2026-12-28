package com.vortx.android.player

import com.vortx.android.assertDiagnosticOmits
import com.vortx.android.player.subtitles.TimedCue
import com.vortx.android.profile.LayoutMemoryPreferences
import com.vortx.android.profile.UserProfile
import com.vortx.android.sources.trackViewerScope
import org.junit.Assert.*
import org.junit.Test

class CaptionReadingTest {
    @Test fun originalBasicsAndExplicitPhrasesBeatAmbiguousGlyphs() {
        val reader = CaptionPronunciation()
        val read = reader.read("你好，銀行！音乐 银行 行")!!
        assertEquals("nǐ hǎo yín háng yīn yuè yín háng [行]", read.pinyin)
        assertEquals(listOf("你好", "銀行", "音乐", "银行", "行"), read.words.keys.toList())
        assertTrue(read.words["行"] == null)
        assertNull(reader.read("No caption text 123 🫖"))
        assertNull(reader.read(""))
    }

    @Test fun unsupportedAndUntransliteratedCharactersSurviveAsWholeGlyphs() {
        val queried = mutableListOf<String>()
        val reader = CaptionPronunciation(platform = { queried += it; if (it == "云") "yún" else it })
        val reading = reader.read("云𠀀云")!!
        assertEquals("yún [𠀀] yún", reading.pinyin)
        assertEquals(listOf("云", "𠀀"), queried)
        assertNull(reading.words["𠀀"])
        assertDiagnosticOmits(reading, "云")
        assertNull(reader.read("你".repeat(4097)))
    }

    @Test fun importedPronunciationsOverrideBasicsAndMatchLongestFirst() {
        val raw = "\uFEFF你\tnǐ\r\n你好\tnǐ hǎo\n你好嗎\tnǐ hǎo ma\n行\tháng\n"
        val dictionary = CaptionPronunciation.dictionary(raw.toByteArray())!!
        val reading = CaptionPronunciation(dictionary).read("你好嗎 行 你好嗎")!!
        assertEquals("nǐ hǎo ma háng nǐ hǎo ma", reading.pinyin)
        assertEquals(listOf("你好嗎", "行"), reading.words.keys.toList())
    }

    @Test fun untrustedDictionariesFailAsAUnit() {
        for (text in listOf("", "a\tx", "好\t", "你好\thǎo", "你\tnǐ\n你\tní", "你\tnǐ\n坏",
                "你\tni3", "你\tnǐ\tmore", "你\tn\u202Ei", "你\thttps://example.invalid", "你".repeat(70000))) {
            assertNull(CaptionPronunciation.dictionary(text.toByteArray()))
        }
        assertNull(CaptionPronunciation.dictionary(byteArrayOf(-1, -2)))
    }

    @Test fun glossaryOnlySavesExplicitWordsAndRejectsStaleCommands() {
        var stored: String? = null
        var active = true
        val glossary = ReadingGlossary({ stored }, { stored = it }, { active && it() })
        assertTrue(glossary.put("你好", "nǐ hǎo"))
        assertEquals("你好\tnǐ hǎo", stored)
        assertFalse(glossary.put("unsupported", "a"))
        val second = ReadingGlossary({ stored }, { stored = it }, { active && it() })
        assertEquals(mapOf("你好" to "nǐ hǎo"), second.words)
        active = false
        assertFalse(second.remove("你好"))
        active = true
        assertTrue(glossary.put("银行", "yín háng"))
        assertFalse(second.remove("你好"))
        assertEquals(2, glossary.words.size)
        assertTrue(glossary.remove("你好"))
        assertTrue(glossary.remove("银行"))
        assertNull(stored)
    }

    @Test fun secondaryUsesIndependentTimeAndAllOverlapsThroughSeeksAndGaps() {
        val original = listOf(TimedCue(100, 200, "first"), TimedCue(150, 300, "next"), TimedCue(320, 410, "last"))
        val track = ReadingTrack(original)
        assertNull(track.at(99, 0))
        assertEquals("first", track.at(100, 0))
        assertEquals("first\nnext", track.at(150, 0))
        assertEquals("next", track.at(200, 0))
        assertNull(track.at(300, 0))
        assertEquals("last", track.at(320, 0))
        assertEquals("first", track.at(350, 250))
        assertEquals("last", track.at(70, -250))
        assertNull(track.at(410, 0))
        assertEquals(100L, original.first().startMs)
        assertNull(track.at(-1, -350))
    }

    @Test fun conversionOnlyRunsForChangedTextAndNeverPublishesAcrossASeekOrRetirement() = kotlinx.coroutines.runBlocking {
        var current = true
        var caption: String? = "你好"
        var calls = 0
        val delivered = mutableListOf<String?>()
        val reader = CaptionPronunciation()
        val sampler = ReadingSampler()
        suspend fun tick(during: () -> Unit = {}) {
            sampler.sample({ caption }, { current }, { calls++; during(); reader.read(it) },
                { delivered += it?.pinyin })
        }
        tick()
        repeat(10) { tick() }
        assertEquals(1, calls)
        assertEquals("nǐ hǎo", delivered.last())
        caption = null
        tick()
        assertNull(delivered.last())
        caption = "银行"
        tick { caption = "今天" }
        assertNull(delivered.last())
        tick()
        assertEquals("jīn tiān", delivered.last())
        caption = "你"
        tick { current = false }
        assertNull(delivered.last())
        assertFalse(delivered.contains("yín háng"))
        assertFalse(delivered.contains("nǐ"))
    }

    @Test fun optionalPlayerReadsFinalCuesWithoutMountingAndRetiresWithItsViewer() {
        val base = listOf(java.io.File("src"), java.io.File("app/src"), java.io.File("android/app/src")).first { it.isDirectory }
        fun source(name: String, scope: String = "main") =
            base.resolve("$scope/kotlin/com/vortx/android/player/$name.kt").readText()
        val screen = source("PlayerScreen")
        val chrome = source("PlayerChrome")
        assertTrue("rememberCaptionReading(" in screen && "ControlSheet.READING" in chrome && "CaptionReadingOverlay(" in chrome)
        assertTrue("player.currentCues.cues" in source("ExoPlayerEngine"))
        assertTrue("getPropertyString(\"sub-text\")" in source("mpv/MpvPlayer", "full"))
        val controls = source("CaptionReadingControls")
        for (call in listOf("beginSubtitleSelection(", "selectSubtitleTrack(", "setSubtitleDelay(",
                "takePersistableUriPermission(", "DiagnosticsLog", "rememberSaveable", "OkHttp")) assertFalse(call, call in controls)
        for (guard in listOf("Intent.EXTRA_LOCAL_ONLY", "ViewerSubtitleFile.readCapped(", "CaptionViewer.current(",
                "repeatOnLifecycle(", "isSubtitleSelectionCurrent(", "Han-Latin")) assertTrue(guard, guard in controls)
        assertTrue("retainReadingGlossaries(" in base.resolve("main/kotlin/com/vortx/android/profile/ProfileStore.kt").readText())
        assertTrue("clearReadingGlossaries(" in base.resolve("main/kotlin/com/vortx/android/VortXApplication.kt").readText())
    }

    @Test fun rejectOtherLanguageMetadataAndMixedKoreanOrJapaneseCues() {
        for (lang in listOf("ja", "JPN", "ko-KR", "kor", "en", "jp", "eng", "fr", "yue"))
            assertFalse(lang, acceptsReadingLanguage(lang))
        for (lang in listOf(null, "", "und", "zh", "cmn", "chi", "zh-Hans", "zh_HK", "zho"))
            assertTrue(lang, acceptsReadingLanguage(lang))
        for (line in listOf("今天です", "中文テスト", "中文한국어", "中文ｶ", "中文ᄀ"))
            assertNull(CaptionPronunciation().read(line))
    }

    @Test fun rosterRemovalAccountReplacementAndKidsChangeRetireOnlyReadingSlots() {
        val first = UserProfile("same", "one", "1")
        val other = UserProfile("other", "two", "2")
        fun slot(profile: UserProfile) = if (profile.usesOwnAccount) "separate" else "shared"
        fun key(owner: String, profile: UserProfile, generation: Long = 1L) =
            readingGlossaryKey(owner, trackViewerScope(owner, profile.id, slot(profile)), generation, "binding")
        val old = key("account", first)
        val active = key("account", other)
        val reassigned = key("account", first.copy(usesOwnAccount = true))
        val unrelated = "look"
        assertNotEquals(old, reassigned)
        assertNotEquals(old, key("account", first, 2))
        assertNotEquals(old, key("different", first))
        assertFalse("same" in old || "account" in old || "shared" in old)
        val file = LayoutMemoryPreferences(mapOf(old to "旧", active to "新", unrelated to "keep"))
        retainReadingGlossaries(file, "account", 1, listOf(first.copy(usesOwnAccount = true), other), ::slot)
        assertEquals(setOf(active, unrelated), file.all.keys)
        file.edit().putString(reassigned, "重新").apply()
        retainReadingGlossaries(file, "account", 1, listOf(first.copy(usesOwnAccount = true)), ::slot)
        assertEquals(setOf(reassigned, unrelated), file.all.keys)
        retainReadingGlossaries(file, "account", 1, listOf(first.copy(usesOwnAccount = true, isKids = true)), ::slot)
        assertEquals(setOf(unrelated), file.all.keys)
        val independent = key("another", first)
        file.edit().putString(old, "旧").putString(independent, "留").putString("reading.v1.legacy", "旧").apply()
        retainReadingGlossaries(file, "account", 1, listOf(first.copy(pin = "pin")), ::slot)
        assertEquals(setOf(independent, unrelated), file.all.keys)
        clearReadingGlossaries(file)
        assertEquals(setOf(unrelated), file.all.keys)
    }

    @Test fun relinkingAParentOrRevisitingTheSameSlotCannotReadTheOldDictionary() {
        fun link(primary: String, generation: Long = 1L, revision: Long = 1L): PlayerAuthority {
            fun profile(kind: String, value: String) = org.json.JSONObject()
                .put("account", org.json.JSONObject().put("kind", kind).put("value", value))
                .put("parental", org.json.JSONObject().put("kids", false)).put("deleted", false)
            val main = profile("own", primary).put("owner", true)
            val users = org.json.JSONObject().put("guest", profile("shared", "main")).put("main", main)
            val binding = org.json.JSONObject().put("account", main.getJSONObject("account"))
                .put("revision", revision).put("transactionId", "relink-$revision")
            val slots = org.json.JSONObject().put("main", org.json.JSONObject().put("activeBinding", binding))
            val state = org.json.JSONObject().put("roster", org.json.JSONObject().put("profiles", users))
                .put("nativeSync", org.json.JSONObject().put("accountSlots", slots))
            val native = com.vortx.android.data.ContinueWatchingOwner("guest", "scope", "account.test", true, 9L)
            val proof = com.vortx.android.home.RecommendationOwner.capture("test", generation, "guest", native, state) { true }
            return PlayerAuthority("test", generation, requireNotNull(proof))
        }
        val original = link("first")
        val changed = link("second")
        val scope = trackViewerScope("test", "guest", "main")
        fun key(who: PlayerAuthority) = readingGlossaryKey(who.account, scope, who.generation, who.slot)
        assertEquals(key(original), key(link("first")))
        val temp = org.junit.rules.TemporaryFolder()
        temp.create()
        try {
            val episode = requireNotNull(com.vortx.android.player.subtitles.CaptionEpisode.create("tt1234567", 1, 1, "tt1234567:1:1"))
            val doc = com.vortx.android.player.subtitles.SeasonCaptionDocument.parse("S01E01.srt",
                "1\n00:00:01,000 --> 00:00:02,000\nLine\n\n".toByteArray())
            val batch = com.vortx.android.player.subtitles.SeasonCaptionReview.start(listOf(episode), listOf(doc))
            fun store(who: PlayerAuthority) = com.vortx.android.player.subtitles.SeasonCaptionStore(
                temp.root, who.account, "guest", who.slot, episode)
            assertTrue(store(original).save(batch, store(original).snapshot()!!) { true })
            assertNotNull(store(link("first")).snapshot()!!.active)
            assertNull(store(changed).snapshot()!!.active)
            assertNull(store(link("first", revision = 2)).snapshot()!!.active)
            assertNull(store(link("first", generation = 2)).snapshot()!!.active)
        } finally { temp.delete() }
        for (other in listOf(changed, link("first", revision = 2), link("first", generation = 2))) {
            assertNotEquals(original.slot, other.slot)
            assertNotEquals(key(original), key(other))
        }
        val sibling = readingGlossaryKey("test", trackViewerScope("test", "other", "main"), 1, original.slot)
        val file = LayoutMemoryPreferences(mapOf(key(original) to "词", key(changed) to "新", sibling to "留", "look" to "keep"))
        retainReadingBinding(file, key(changed))
        assertEquals(setOf(key(changed), sibling, "look"), file.all.keys)
        retainReadingBinding(file, key(original))
        assertEquals(setOf(sibling, "look"), file.all.keys)
    }

    @Test fun leavingAnInnerPageRetiresItsRemoveAndTrackSelectionEvenOnImmediateReturn() {
        val remove = ReadingVisit(ReadingPage.GLOSSARY)
        val pick = ReadingVisit(ReadingPage.PICK_TRACK)
        assertTrue(remove.current(remove))
        assertTrue(pick.current(pick))
        for (page in ReadingPage.entries) {
            val now = ReadingVisit(page)
            assertFalse(remove.current(now))
            assertFalse(pick.current(now))
        }
    }

    @Test fun deniedReaderCannotReadAnOldGlossaryEvenIfLaterReadmitted() {
        var confirmed = false
        var reads = 0
        val stale = ReadingGlossary({ reads++; "中国\tzhōng guó" }, { fail("stale write") }, { confirmed && it() })
        assertTrue(stale.words.isEmpty())
        assertEquals(0, reads)
        confirmed = true
        assertFalse(stale.put("你", "nǐ"))
        assertEquals(0, reads)
    }

    @Test fun glossaryRefusesAnOverflowWithoutEvictingSavedWords() {
        var raw: String? = null
        val store = ReadingGlossary({ raw }, { raw = it }, { it() })
        repeat(ReadingGlossary.LIMIT) { assertTrue(store.put((0x4e00 + it).toChar().toString(), "yī")) }
        val saved = raw
        assertFalse(store.put("你好", "nǐ hǎo"))
        assertEquals(saved, raw)
    }

    @Test fun aLocalWebVttFollowsTheSameClockAsAFileAlreadyOpenedByTheViewer() {
        val file = com.vortx.android.player.subtitles.ViewerSubtitleFile.load(
            "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\n<b>Example</b>\n".toByteArray(), "")
            as com.vortx.android.player.subtitles.ViewerSubtitleFile.Result.Loaded
        val track = ReadingTrack(file.cues)
        assertEquals("Example", track.at(1250, 250))
        assertNull(track.at(2250, 250))
        assertNull(track.at(999, 0))
    }

    @Test fun corruptOrOverLimitGlossariesAndFailedWritesCannotReplaceTheSnapshot() {
        val full = (0..ReadingGlossary.LIMIT).joinToString("\n") { (0x4e00 + it).toChar().toString() + "\tyī" }
        for (original in listOf("", "你\tnǐ\nbad", full, "x".repeat(70000))) {
            var raw = original
            val glossary = ReadingGlossary({ raw }, { raw = it.orEmpty() }, { it() })
            assertFalse(glossary.put("你好", "nǐ hǎo"))
            assertEquals(original, raw)
        }
        val badType = ReadingGlossary({ throw ClassCastException() }, { fail("replace invalid type") }, { it() })
        assertFalse(badType.put("我", "wǒ"))
        val refused = ReadingGlossary({ null }, {}, { it() })
        assertFalse(refused.put("我", "wǒ"))
        assertTrue(refused.words.isEmpty())
    }
}

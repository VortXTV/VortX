package com.vortx.android.player

import com.vortx.android.model.MediaRef
import com.vortx.android.model.Playable
import com.vortx.android.model.TrackPreferences
import com.vortx.android.sources.SeriesSourceStickyPersistence
import com.vortx.android.sources.SeriesSubtitleChoice
import com.vortx.android.sources.SeriesSubtitleMemory
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The Android port of `app/Tests/SeriesSubtitleContinuityTests.swift`: per-series subtitle memory. */
class SeriesSubtitleContinuityTest {
    private class MemoryPersistence : SeriesSourceStickyPersistence {
        val values = mutableMapOf<String, String>()
        override fun read(key: String): String? = values[key]
        override fun write(key: String, value: String): Boolean { values[key] = value; return true }
        override fun contains(key: String): Boolean = key in values
    }

    private val nextAudio = listOf(PlayerTrack(1, "Japanese", "jpn"), PlayerTrack(2, "English", "eng", selected = true),
        PlayerTrack(3, "French", "fre"))
    private val nextSubs = listOf(PlayerTrack(1, "English", "eng"), PlayerTrack(2, "Francais", "fre"))
    private fun prefs(policy: TrackPreferences.ForcedPolicy) =
        TrackPreferences(listOf("en"), listOf("en"), policy, listOf("commentary", "sdh"))

    // A confirmed device owner: the memory reads and writes nothing without one (SeriesSubtitleMemoryAccountOwnerTest).
    private fun store(persistence: MemoryPersistence = MemoryPersistence(), profile: () -> String = { "profile-a" }) =
        SeriesSubtitleMemory(persistence, activeProfileId = profile, nowMs = { 1_000L }, owner = { "account-a" })

    @Test
    fun nextEpisodeReappliesRememberedEmbeddedSubtitleOverForcedPolicy() {
        val forcedOnly = prefs(TrackPreferences.ForcedPolicy.FORCED)
        assertEquals("the policy alone turns subtitles off", TrackSelector.SUBTITLE_OFF,
            TrackSelector.select(nextAudio, nextSubs, forcedOnly).subtitleId)
        val memory = store()
        memory.recordOn("fixture-series", "eng", SeriesSubtitleChoice.Kind.EMBEDDED, forced = false)
        val decision = SeriesSubtitleContinuity.decide(nextAudio, nextSubs, forcedOnly, memory.choice("fixture-series"))
        assertEquals(1, decision.track)
        assertTrue(decision.visible)
        assertEquals(SeriesSubtitleContinuity.Source.SERIES_MEMORY, decision.source)
        assertEquals(SeriesSubtitleContinuity.External.None, decision.external)
    }

    @Test
    fun forcedFileFollowsTheSeriesAndOriginalInstallationOnly() {
        val file = AddonSubtitle("episode-1", "https://cdn.invalid/file.srt", "eng", "Fixture", "Signs",
            "https://fixture.invalid/private-options/manifest.json", forced = true)
        val next = file.copy(id = "episode-2", url = "https://other.invalid/next.srt", lang = "en",
            releaseName = "Episode_FORCED.srt", forced = false)
        val other = next.copy(originalInstalledBase = "https://fixture.invalid/other/manifest.json")
        val full = next.copy(releaseName = "Unforced")
        val binding = requireNotNull(AutomaticCaptionChoice.forcedInstallation(file, "series"))
        assertEquals(64, binding.length)
        assertNull(AutomaticCaptionChoice.forcedInstallation(full, "series"))
        assertNull(AutomaticCaptionChoice.forcedInstallation(file.copy(lang = "und"), "series"))
        assertNull(AutomaticCaptionChoice.forcedInstallation(file.copy(originalInstalledBase = null), "series"))
        val offers = listOf(full, other, next)
        fun choose(rows: List<AddonSubtitle>, series: String = "series") =
            AutomaticCaptionChoice.rememberedForced(rows, binding, series, listOf("commentary"))
        assertEquals(next, choose(offers))
        assertNull(choose(offers, "different"))
        assertNull(choose(listOf(full, other)))
        assertNull(choose(listOf(next, file)))
        assertNull(choose(listOf(next.copy(releaseName = "Commentary_FORCED"))))
        val brazil = requireNotNull(AutomaticCaptionChoice.forcedInstallation(file.copy(lang = "pob"), "series"))
        val choices = listOf("pt-PT", "por", "pt", "pt-BR").map { next.copy(lang = it) }
        assertEquals(choices.last(), AutomaticCaptionChoice.rememberedForced(choices, brazil, "series", emptyList()))
        assertEquals(brazil, AutomaticCaptionChoice.forcedInstallation(next.copy(lang = "por_BR"), "series"))
        assertNull(AutomaticCaptionChoice.forcedInstallation(next.copy(lang = "pob-PT"), "series"))
        val script = requireNotNull(AutomaticCaptionChoice.forcedInstallation(file.copy(lang = "zh-Hant"), "series"))
        assertNull(AutomaticCaptionChoice.rememberedForced(listOf(next.copy(lang = "zh-Hans")), script, "series", emptyList()))

        val disk = MemoryPersistence()
        store(disk).recordOn("series", "eng", SeriesSubtitleChoice.Kind.ADDON, true, binding)
        val saved = store(disk).choice("series")
        assertFalse(disk.values.values.single().contains("fixture.invalid"))
        assertFalse(disk.values.values.single().contains("private-options"))
        assertNull(store(disk) { "other-profile" }.choice("series"))
        val tracks = nextSubs + PlayerTrack(4, "Signs", "eng", forced = true)
        fun decision(value: SeriesSubtitleChoice?) = SeriesSubtitleContinuity.decide(nextAudio, tracks,
            prefs(TrackPreferences.ForcedPolicy.ALWAYS), value, preferAddonSubtitles = true)
        val waiting = decision(saved)
        assertEquals(binding, waiting.forcedInstallation)
        assertFalse(waiting.visible)
        assertEquals(TrackSelector.SUBTITLE_OFF, waiting.track)
        assertEquals(SeriesSubtitleContinuity.External.None, waiting.external)
        store(disk).recordOff("series")
        assertNull(decision(store(disk).choice("series")).forcedInstallation)
        for (tag in listOf(null, "eng")) {
            store(disk).recordOn("series", tag, SeriesSubtitleChoice.Kind.ADDON, true)
            val missing = decision(store(disk).choice("series"))
            assertNull(missing.forcedInstallation)
            assertFalse(missing.visible)
            assertEquals(SeriesSubtitleContinuity.External.None, missing.external)
        }
        val prior = SeriesSubtitleMemory.decode(
            """{"show":{"enabled":true,"language":"en","kind":"addon","forced":false,"ts":100}}""").getValue("show")
        assertTrue(decision(prior).visible)
        assertEquals(SeriesSubtitleContinuity.External.Language("en"), decision(prior).external)
    }

    @Test
    fun explicitOffWinsOverAlwaysAndHoldsTheTrackHidden() {
        val memory = store()
        memory.recordOn("fixture-series", "en", SeriesSubtitleChoice.Kind.EMBEDDED, forced = false)
        memory.recordOff("fixture-series")
        val choice = requireNotNull(memory.choice("fixture-series"))
        assertFalse(choice.enabled)
        assertEquals("en", choice.language)
        val off = SeriesSubtitleContinuity.decide(nextAudio, nextSubs, prefs(TrackPreferences.ForcedPolicy.ALWAYS), choice)
        assertFalse(off.visible)
        assertEquals(1, off.track)
        assertEquals(SeriesSubtitleContinuity.External.None, off.external)
        assertNull(SeriesSubtitleContinuity.externalLanguages(off.external, { true }, listOf("en")))
    }

    @Test
    fun resetReturnsThisSeriesToTheCurrentProfileWithoutChangingAnotherSeries() {
        val memory = store()
        val policy = prefs(TrackPreferences.ForcedPolicy.ALWAYS)
        memory.recordOff("first")
        memory.recordOff("second")
        val selected = requireNotNull(memory.review("first"))
        val before = SeriesSubtitleContinuity.decide(nextAudio, nextSubs, policy, selected.choice)
        assertEquals(SeriesSubtitleContinuity.Source.SERIES_MEMORY, before.source)
        assertFalse(before.visible)
        assertTrue(memory.reset(selected, "first") { true })
        val after = SeriesSubtitleContinuity.decide(nextAudio, nextSubs, policy, memory.choice("first"))
        assertEquals(SeriesSubtitleContinuity.decide(nextAudio, nextSubs, policy, null), after)
        assertEquals(SeriesSubtitleContinuity.Source.POLICY, after.source)
        assertEquals(false, memory.choice("second")?.enabled)
    }

    @Test
    fun missingRememberedLanguageFetchesExternalInThatLanguageDespiteThePolicyVeto() {
        val choice = SeriesSubtitleChoice(true, "es", SeriesSubtitleChoice.Kind.ADDON, false, 0.0)
        val decision = SeriesSubtitleContinuity.decide(nextAudio, nextSubs, prefs(TrackPreferences.ForcedPolicy.FORCED), choice)
        assertFalse(decision.visible)
        assertEquals(SeriesSubtitleContinuity.External.Language("es"), decision.external)
        assertEquals(listOf("es"), SeriesSubtitleContinuity.externalLanguages(decision.external, { false }, listOf("en")))
        val preferAddon = SeriesSubtitleContinuity.decide(nextAudio, nextSubs, prefs(TrackPreferences.ForcedPolicy.FORCED),
            choice.copy(language = "en"), preferAddonSubtitles = true)
        assertEquals(1, preferAddon.track)
        assertTrue(preferAddon.visible)
        assertEquals(SeriesSubtitleContinuity.External.Language("en"), preferAddon.external)
    }

    @Test
    fun noMemoryKeepsThePolicyAndHoldsTheChainTrackHidden() {
        val policy = SeriesSubtitleContinuity.decide(nextAudio, nextSubs, prefs(TrackPreferences.ForcedPolicy.FORCED), null)
        assertEquals(SeriesSubtitleContinuity.Source.POLICY, policy.source)
        assertEquals(SeriesSubtitleContinuity.External.Policy, policy.external)
        assertEquals(1, policy.track)
        assertFalse(policy.visible)
        assertEquals(listOf("en"), SeriesSubtitleContinuity.externalLanguages(policy.external, { true }, listOf("en")))
        assertNull(SeriesSubtitleContinuity.externalLanguages(policy.external, { false }, listOf("en")))
        val always = SeriesSubtitleContinuity.decide(nextAudio, nextSubs, prefs(TrackPreferences.ForcedPolicy.ALWAYS), null)
        assertEquals(1, always.track)
        assertTrue(always.visible)
    }

    @Test
    fun forcedAndFullMemoriesPickTheirOwnKindOfTrack() {
        val anime = listOf(PlayerTrack(1, "Signs & Songs", "eng", forced = true), PlayerTrack(2, "English SDH", "eng"),
            PlayerTrack(3, "Full Subtitles", "eng"))
        val full = SeriesSubtitleChoice(true, "en", SeriesSubtitleChoice.Kind.EMBEDDED, false, 0.0)
        assertEquals(3, SeriesSubtitleContinuity.decide(nextAudio, anime, prefs(TrackPreferences.ForcedPolicy.FORCED), full).track)
        assertEquals(1, SeriesSubtitleContinuity.decide(nextAudio, anime, prefs(TrackPreferences.ForcedPolicy.FORCED),
            full.copy(forced = true)).track)
    }

    @Test
    fun storeIsPerProfileBoundedAndUsesTheAppleShape() {
        val persistence = MemoryPersistence()
        var profile = "profile-a"
        val memory = store(persistence) { profile }
        memory.recordOn("series", "jpn", SeriesSubtitleChoice.Kind.EMBEDDED, forced = true)
        val saved = JSONObject(persistence.values.getValue("stremiox.seriesSubtitleMemory.profile-a")).getJSONObject("series")
        assertEquals(true, saved.getBoolean("enabled"))
        assertEquals("ja", saved.getString("language"))
        assertEquals("embedded", saved.getString("kind"))
        assertEquals(true, saved.getBoolean("forced"))
        assertTrue(saved.has("ts"))
        profile = "profile-b"
        assertNull(memory.choice("series"))
        memory.recordOff("series")
        assertNull(requireNotNull(memory.choice("series")).language)
        profile = "profile-a"
        assertTrue(requireNotNull(memory.choice("series")).enabled)
        memory.recordOn("", "en", SeriesSubtitleChoice.Kind.EMBEDDED, forced = false)
        assertNull(memory.choice(""))
        memory.recordOn("und", "und", SeriesSubtitleChoice.Kind.EMBEDDED, forced = false)
        assertNull(requireNotNull(memory.choice("und")).language)
        for (index in 0 until 205) memory.recordOn("cap-$index", "en", SeriesSubtitleChoice.Kind.EMBEDDED, false)
        assertTrue(JSONObject(persistence.values.getValue("stremiox.seriesSubtitleMemory.profile-a")).length() <= 200)
        assertNull(SeriesSubtitleMemory.decode("""{"series":{"enabled":true}}""")["series"])
        assertFalse("device-local until it has its own synced model",
            com.vortx.android.backup.SettingsBackup.isSyncable(SeriesSubtitleMemory.storageKey("profile-a")))
    }

    @Test
    fun seriesKeyComesFromTheShowIdentityNeverAMovie() {
        val episode = Playable(url = "https://example.invalid/e", title = "E",
            mediaRef = MediaRef(isSeries = true, imdb = "tt0000001", season = 1, episode = 2))
        assertEquals("tt0000001", seriesSubtitleKey(episode))
        assertEquals("tmdb:42", seriesSubtitleKey(episode.copy(mediaRef = MediaRef(isSeries = true, tmdb = 42))))
        assertNull(seriesSubtitleKey(episode.copy(mediaRef = MediaRef(isSeries = false, imdb = "tt0000002"))))
        assertNull(seriesSubtitleKey(episode.copy(mediaRef = null)))
    }
}

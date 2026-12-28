package com.vortx.android.player

import com.vortx.android.player.audio.AudioRoute
import com.vortx.android.player.audio.AudioRouteKind
import com.vortx.android.player.audio.AudioRoutePolicy
import com.vortx.android.profile.LayoutMemoryPreferences
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.time.LocalTime
import org.junit.Assert.*
import org.junit.Test

class SoundRulesTest {
    private val rules = SoundRules(nightEnabled = true)
    private val ready = SessionAudioPresetState(SessionAudioPreset.NORMAL, SessionAudioPresetAvailability.READY)
    private val night = LocalTime.of(23, 17)

    @Test fun localWindowsAreOptInHalfOpenAndCrossMidnight() {
        assertFalse(SoundRules().nightAt(night))
        assertFalse(rules.nightAt(LocalTime.of(21, 59, 59)))
        assertTrue(rules.nightAt(LocalTime.of(22, 0)))
        assertTrue(rules.nightAt(LocalTime.MIDNIGHT))
        assertTrue(rules.nightAt(LocalTime.of(6, 59, 59)))
        assertFalse(rules.nightAt(LocalTime.of(7, 0)))
        assertFalse(rules.copy(end = rules.start).nightAt(night))
        val day = rules.copy(start = 120, end = 180)
        assertTrue(day.nightAt(LocalTime.of(2, 0)))
        assertFalse(day.nightAt(LocalTime.of(3, 0)))
        assertFalse(day.nightAt(night))
    }

    @Test fun manualSelectionWinsAcrossResumeAndOutputRefreshUntilClearedOrReplaced() {
        val session = NightSoundSession()
        assertNull(session.next(SoundRules(), night, ready))
        assertEquals(SessionAudioPreset.NIGHT, session.next(rules, night, ready))
        val active = ready.copy(selected = SessionAudioPreset.NIGHT)
        assertNull(session.next(rules, night, active))
        assertEquals(SessionAudioPreset.NORMAL, session.next(rules, LocalTime.NOON, active))
        session.choose(SessionAudioPreset.NORMAL)
        assertNull(session.next(rules, night, ready))
        session.choose(SessionAudioPreset.DIALOGUE)
        assertEquals(SessionAudioPreset.DIALOGUE, session.next(rules, night, ready.copy(outputScope = Any())))
        assertEquals(SessionAudioPreset.DIALOGUE, session.next(rules, LocalTime.NOON, ready))
        for (status in SessionAudioPresetAvailability.entries - SessionAudioPresetAvailability.READY) {
            assertNull(session.next(rules, night, ready.copy(availability = status)))
        }
        assertNull(session.next(rules, night, ready.copy(selected = null)))
        assertEquals(SessionAudioPreset.NIGHT, NightSoundSession().next(rules, night, ready))
        session.followSchedule()
        assertEquals(SessionAudioPreset.NIGHT, session.next(rules, night, ready))
        assertEquals(SessionAudioPreset.NORMAL, session.next(rules, LocalTime.NOON, active))
    }

    @Test fun ceilingClampsControlsAndInvalidLevelsWithoutRaisingQuieterAudio() {
        assertEquals(100, SoundRules().ceiling)
        val limited = rules.copy(ceiling = 35)
        for (level in listOf(100.0, 35.1, 120.0)) assertEquals(35.0, limited.limit(level), 0.0)
        assertEquals(12.5, limited.limit(12.5), 0.0)
        for (level in listOf(Double.NaN, Double.NEGATIVE_INFINITY, Double.POSITIVE_INFINITY, -1.0))
            assertEquals(0.0, limited.limit(level), 0.0)
        assertEquals(listOf(0, 12, 25, 35), limited.volumeSteps(listOf(0, 25, 50, 75, 100, 12)))
    }

    @Test fun loweringTheLimitRevokesBoostAndStalePicksWithoutRemovingThePreset() {
        val gain = PlaybackGain { true }
        val track = Any()
        gain.attach(track) { 1 }
        assertTrue(gain.select(SessionAudioPreset.NIGHT, gain.presetState()))
        assertTrue(gain.toggle(checkNotNull(gain.offer())))
        val stale = checkNotNull(gain.offer())
        gain.setCeiling(50)
        assertNull(gain.offer())
        assertFalse(gain.enabledFor(track))
        assertFalse(gain.toggle(stale))
        assertEquals(SessionAudioPreset.NIGHT, gain.presetState().selected)
        gain.invalidate()
        assertNull(gain.offer())
        gain.setCeiling(100)
        assertFalse(gain.toggle(stale))
        assertFalse(checkNotNull(gain.offer()).enabled)
    }

    @Test fun codecExceptionsApplyAtLoadAndRouteChangesOnlyToRequestedPassthrough() {
        val hdmi = AudioRoute(AudioRouteKind.HDMI, 8)
        val bt = AudioRoute(AudioRouteKind.BLUETOOTH, 2)
        val pass = AudioOutputMode.PASSTHROUGH
        val exclusions = setOf(ReceiverCodec.DTS, ReceiverCodec.EAC3)
        assertEquals("ac3,truehd", AudioRoutePolicy.mpvOptions(pass, hdmi, exclusions).toMap()["audio-spdif"])
        assertEquals("ac3,truehd", AudioRoutePolicy.mpvLiveProperties(pass, hdmi, exclusions).toMap()["audio-spdif"])
        for (mode in AudioOutputMode.entries) {
            assertNull(AudioRoutePolicy.mpvOptions(mode, bt, exclusions).toMap()["audio-spdif"])
            assertEquals("", AudioRoutePolicy.mpvLiveProperties(mode, bt, exclusions).toMap()["audio-spdif"])
            if (mode != pass) assertEquals("", AudioRoutePolicy.mpvLiveProperties(mode, hdmi, exclusions).toMap()["audio-spdif"])
        }
        assertNull(AudioRoutePolicy.mpvOptions(pass, hdmi, ReceiverCodec.entries.toSet()).toMap()["audio-spdif"])
        assertEquals("", AudioRoutePolicy.mpvLiveProperties(pass, hdmi, ReceiverCodec.entries.toSet()).toMap()["audio-spdif"])
        assertEquals(AudioRoutePolicy.SPDIF_CODECS, AudioRoutePolicy.mpvOptions(pass, hdmi).toMap()["audio-spdif"])
    }

    @Test fun completeRosterRemovesOnlyTheMissingOrReboundViewersSoundSlotsEvenWithoutCaptionEdits() {
        val file = LayoutMemoryPreferences()
        val roster = mapOf("keep" to "first", "deleted" to "second", "relinked" to "third")
        fun key(account: String, id: String) = requireNotNull(CaptionViewer.key(account, id))
        for (account in listOf("current", "other")) {
            retainSoundPreferences(file, account, roster)
            for (id in roster.keys) {
                val viewer = key(account, id)
                assertTrue(SoundRulesFile(file, viewer).replace(SoundRules(), rules.copy(ceiling = 35)) { true })
                file.edit().putString("sound.v1.$viewer", "NORMAL").apply()
            }
        }
        retainSoundPreferences(file, "current", mapOf("keep" to "first", "relinked" to "fourth"))
        retainSoundPreferences(file, "current", roster)
        for (account in listOf("current", "other")) for (id in roster.keys) {
            val viewer = key(account, id)
            val keep = account == "other" || id == "keep"
            assertEquals(if (keep) 35 else 100, SoundRulesFile(file, viewer).read().ceiling)
            assertEquals(if (keep) "NORMAL" else null, file.getString("sound.v1.$viewer", null))
        }
    }

    @Test fun localRulesNeverAdoptOrOverwriteAnotherViewerOrAStaleSelection() {
        val file = LayoutMemoryPreferences()
        val a = SoundRulesFile(file, "one")
        val b = SoundRulesFile(file, "two")
        assertFalse(a.replace(SoundRules(), rules) { false })
        assertTrue(file.all.isEmpty())
        assertTrue(a.replace(SoundRules(), rules) { true })
        assertEquals(rules, a.read())
        assertEquals(SoundRules(), b.read())
        assertFalse(a.replace(SoundRules(), rules.copy(ceiling = 35)) { true })
        assertTrue(b.replace(SoundRules(), rules.copy(ceiling = 55)) { true })
        assertTrue(a.replace(rules, SoundRules()) { true })
        assertEquals(1, file.all.size)
        assertEquals(55, b.read().ceiling)
        assertEquals(SoundRules(), a.read())
    }

    @Test fun routeExplanationsComeFromThePlayerReadingOnly() {
        assertEquals(SoundPath.UNKNOWN, soundPath(null))
        assertEquals(SoundPath.UNKNOWN, soundPath(AudioOutputReading(activeRoute = AudioRouteKind.HDMI)))
        for (inconsistent in listOf(AudioOutputReading(pcmChannels = 0), AudioOutputReading(pcmChannels = 2, encoded = true))) {
            assertEquals(SoundPath.UNKNOWN, soundPath(inconsistent))
            assertEquals("Unavailable", SoundPanelFacts(output = inconsistent).outputLabel)
        }
        assertEquals(SoundPath.DECODED, soundPath(AudioOutputReading(pcmChannels = 6)))
        assertEquals(SoundPath.ENCODED, soundPath(AudioOutputReading(encoded = true)))
    }

    @Test fun everyPlayerLoadUsesTheCappedLevelBeforePlaybackAndProtectsPrivatePicks() {
        val root = File("src/main/kotlin/com/vortx/android")
        val screen = File(root, "player/PlayerScreen.kt").readText()
        val loads = screen.substringAfter("val engine: PlayerEngine = if (carried != null)")
            .substringBefore("// withContext above may have returned")
        assertEquals(4, loads.split("prepareAndLoadEngine(").size - 1)
        for (setup in loads.split("prepareAndLoadEngine(").dropLast(1)) assertTrue("applyInitialSound(" in setup)
        assertTrue("soundRules.limit(v)" in screen)
        assertTrue("engine.setVolume(100.0)" !in screen)
        assertTrue("if (!privateSound) PlayerVolumeSettings.setVolume" in screen)
        assertTrue("if (!privateSound) AudioOutputMode.setCurrent" in screen)
        assertTrue("nightSession.choose(preset)" in screen)
        assertTrue("NightSoundEffect(" in screen)
        assertTrue("gain.setCeiling(" in File(root, "player/ExoPlayerEngine.kt").readText())
        val alternate = File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()
        assertTrue("mpvOptions(appContext, soundRules.decode)" in alternate)
        assertTrue("mpvLiveProperties(appContext, soundRules.decode)" in alternate)
        for (path in listOf("ui/screens/PlaybackSettingsScreen.kt", "ui/tv/TvSettingsScreen.kt")) {
            val host = File(root, path).readText()
            assertTrue(path, "SoundSettingsRows(" in host && "if (MpvEngineFactory.isBundled)" in host)
        }
        assertTrue("SoundRulesFile(file, key).key" in File(root, "player/SavedSoundPreset.kt").readText())
    }

    @Test fun scheduleProcessesOnlyEligiblePcmAndReleasesAtTheEndOfTheWindow() {
        val key = Any()
        val gain = PlaybackGain { true }
        val processor = LimitedPcm16(1)
        var output: Int? = 7
        gain.attach(key) { output }
        val session = NightSoundSession()
        fun sample(time: LocalTime): Int {
            val shown = gain.presetState()
            session.next(rules, time, shown)?.let { assertTrue(gain.select(it, shown)) }
            val input = ByteBuffer.allocateDirect(2).order(ByteOrder.nativeOrder())
            input.putShort(30000).flip()
            var sampleValue = 0
            gain.write(key, processor, input) { sampleValue = it.short.toInt(); true }
            return sampleValue
        }
        assertEquals(30000, sample(LocalTime.NOON))
        assertTrue(sample(night) in 6000..7000)
        output = null
        assertEquals(30000, sample(night))
        output = 9
        assertTrue(sample(night) in 6000..7000)
        gain.invalidate()
        assertTrue(sample(night) in 6000..7000)
        assertEquals(30000, sample(LocalTime.of(7, 0)))
    }

    @Test fun soundStringsKeepFormattingAndAccessibleControlsInBothLocales() {
        fun read(directory: String): Map<String, List<String>> {
            val xml = File("src/main/res/$directory/strings_sound_rules.xml")
            assertTrue(directory, xml.isFile)
            val rows = javax.xml.parsers.DocumentBuilderFactory.newInstance().newDocumentBuilder()
                .parse(xml).getElementsByTagName("string")
            return (0 until rows.length).associate { index ->
                val row = rows.item(index)
                assertTrue(row.textContent.isNotBlank())
                row.attributes.getNamedItem("name").nodeValue to
                    Regex("""%[0-9]+\$[ds]|%%""").findAll(row.textContent).map { it.value }.sorted().toList()
            }
        }
        val english = read("values")
        assertEquals(english, read("values-ru"))
        assertTrue("sound_lower" in english && "sound_raise" in english && "sound_settings_title" in english)
    }

    @Test fun cappedOutputMustStartSilentAndConfirmEveryNativeVolumeWrite() {
        val limit = SoundRules(ceiling = 25)
        assertTrue(limit.confirmsVolume(100.0, 25.0))
        assertTrue(limit.confirmsVolume(17.2345, 17.234499))
        for (level in listOf(null, -1.0, 0.0, 24.9, 25.0001, 100.0, Double.NaN, Double.POSITIVE_INFINITY)) {
            assertFalse(limit.confirmsVolume(25.0, level))
        }
        val native = File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()
        assertTrue("""mpv.setOptionString(PROP_VOLUME, "0")""" in native.substringBefore("mpv.init()"))
        assertTrue("soundRules.confirmsVolume(0.0, mpv.getPropertyDouble(PROP_VOLUME))" in native.substringAfter("mpv.init()"))
        val live = native.substringAfter("override fun setVolume(").substringBefore("private val authoredCaptions")
        assertTrue("soundRules.confirmsVolume(" in live && "requestEngineFallback(EngineFallbackReason.AUDIO_OUTPUT_FAILED)" in live)
        assertTrue("volumeRejected" in native.substringAfter("override fun load(").substringBefore("var retireAlignment"))
        assertTrue("volumeRejected" in native.substringAfter("override fun play()").substringBefore("override fun pause()"))
    }

    @Test fun activePreviewsObserveTheViewerLimitIndependentlyOfDeviceVolume() {
        val hero = File("src/main/kotlin/com/vortx/android/ui/tv/TvAmbientHero.kt").readText()
        val layer = hero.substringAfter("internal fun HeroTrailerLayer(").substringBefore("private data class HeroTrailerSettings(")
        assertTrue("rememberSoundSettings(" in layer)
        assertTrue("limit(settings.volume)" in layer)
    }

    @Test fun storageAcceptsOnlyTheClosedLocalSettingsAndRejectsMalformedValues() {
        val custom = rules.copy(start = 1080, end = 450, ceiling = 45, decode = setOf(ReceiverCodec.AC3, ReceiverCodec.TRUEHD))
        assertEquals(custom, SoundRules.decode(custom.encode()))
        assertEquals(SoundRules(), SoundRules.decode(SoundRules().encode()))
        for (bad in listOf(null, "", "1|0|1440|70|", "1|-1|1|100|", "1|1|2|0|", "1|1|2|101|",
            "1|1|2|67|", "1|1|2|60|unknown", "2|1|2|100|", "1|1|2|65|AC3|text")) {
            assertEquals(SoundRules(), SoundRules.decode(bad))
        }
    }
}

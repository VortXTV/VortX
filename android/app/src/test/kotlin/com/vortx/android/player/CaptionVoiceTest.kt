package com.vortx.android.player

import com.vortx.android.player.subtitles.TimedCue
import org.junit.Assert.*
import org.junit.Test

class CaptionVoiceTest {
    private val lines = listOf(TimedCue(100, 600, "First"), TimedCue(800, 2_000, "Second"))
    private val events = mutableListOf<String>()
    private var accepts = true
    private fun reader(cues: List<TimedCue> = lines, offset: Long = 0) = CaptionVoicePlayback.create(
        cues, offset, { text, rate, volume -> events += "$text $rate $volume"; accepts }, { events += "stop" })

    @Test fun acceptsOnlyInstalledOfflineVoices() {
        assertTrue(CaptionVoicePlayback.installed("local", "es", false, emptySet()))
        assertFalse(CaptionVoicePlayback.installed("remote", "es", true, emptySet()))
        assertFalse(CaptionVoicePlayback.installed("pending", "es", false, setOf("notInstalled")))
        assertFalse(CaptionVoicePlayback.installed("remote", "es", false, setOf("networkTts")))
        assertFalse(CaptionVoicePlayback.installed("pending", "es", false, null))
        assertFalse(CaptionVoicePlayback.installed("voice-online", "es", false, emptySet()))
        assertFalse(CaptionVoicePlayback.installed("es-es-network", "es", false, emptySet()))
        assertFalse(CaptionVoicePlayback.installed("", "es", false, emptySet()))
        assertFalse(CaptionVoicePlayback.installed("local", "", false, emptySet()))
    }

    @Test fun readsOnlyOnceWithinShiftedBoundariesAndStopsDuringAStall() {
        val player = reader(offset = 250)!!
        player.sample(349, 2f, 0.4f, 0, 1)
        assertTrue(events.isEmpty())
        player.sample(350, 2f, 0.4f, 10, 1)
        player.sample(400, 2f, 0.4f, 259, 1)
        assertEquals(listOf("First 2.0 0.4"), events)
        player.sample(400, 2f, 0.4f, 260, 1)
        player.sample(849, 2f, 0.4f, 300, 1)
        player.sample(850, 2f, 0.4f, 320, 1)
        assertEquals(listOf("First 2.0 0.4", "stop"), events)
        player.sample(1_050, 1f, 1f, 360, 1)
        player.sample(2_250, 1f, 1f, 380, 1)
        assertEquals(listOf("First 2.0 0.4", "stop", "Second 1.0 1.0", "stop"), events)
    }

    @Test fun mutePauseSeekRateAndRetirementCannotRestartAnInterruptedLine() {
        val player = reader()!!
        player.sample(100, 1f, 0f, 0, 0)
        assertTrue(events.isEmpty())
        player.sample(110, 1f, 1f, 5, 0)
        player.sample(120, 1f, 0f, 10, 0)
        player.sample(130, 1f, 1f, 15, 0)
        player.interrupt()
        player.sample(145, 2f, 1f, 20, 1)
        assertEquals(listOf("First 1.0 1.0", "stop"), events)
        player.sample(900, 1f, 1f, 25, 1)
        player.sample(950, 2f, 1f, 30, 1)
        player.sample(990, 2f, 1f, 35, 1)
        player.sample(130, 1f, 1f, 40, 2)
        player.retire()
        assertFalse(player.sample(980, 1f, 1f, 50, 2))
        assertEquals(listOf("First 1.0 1.0", "stop", "Second 1.0 1.0", "stop", "First 1.0 1.0", "stop"), events)
    }

    @Test fun neverSpeaksSongsInvalidLinesOrMalformedTimelines() {
        val skipped = listOf("♪ skipped", "[singing]", "lyrics", "karaoke", "music", "!", "a".repeat(513))
        val player = reader(skipped.mapIndexed { i, text -> TimedCue(i * 200L, i * 200L + 100, text) })!!
        skipped.indices.forEach { player.sample(it * 200L, 1f, 1f, it * 200L, 1) }
        assertTrue(events.isEmpty())
        assertNull(reader(emptyList()))
        assertNull(reader(lines.reversed()))
        assertNull(reader(listOf(TimedCue(-1, 50, "bad"))))
        assertNull(reader(listOf(TimedCue(100, 100, "bad"))))
        assertNull(reader(offset = Long.MIN_VALUE))
    }

    @Test fun firstVisibleCueSurvivesNestedIntervalsAndBackwardsSeeks() {
        val player = reader(listOf(
            TimedCue(1_000, 4_000, "First"), TimedCue(2_000, 3_000, "Second"),
            TimedCue(2_600, 2_700, "Nested"), TimedCue(3_500, 6_000, "Third"),
        ))!!
        for (position in listOf(2_300L, 2_650L, 3_150L, 3_900L, 4_000L)) {
            player.sample(position, 1f, 1f, position, 1)
        }
        assertEquals(listOf("First 1.0 1.0", "stop"), events)
        player.sample(4_001, 1f, 1f, 4_001, 1)
        player.sample(3_150, 1f, 1f, 4_050, 2)
        assertEquals(listOf("First 1.0 1.0", "stop", "Third 1.0 1.0", "stop", "First 1.0 1.0"), events)
    }

    @Test fun sharedBoundaryDoesNotLaunchEarlyAfterAHandAdjustment() {
        val player = reader(listOf(TimedCue(1_000, 2_000, "One"), TimedCue(2_000, 3_000, "Two")), 400)!!
        player.sample(2_400, 1f, 1f, 10, 1)
        assertTrue(events.isEmpty())
        player.sample(2_401, 1f, 1f, 11, 1)
        assertEquals(listOf("Two 1.0 1.0"), events)
    }

    @Test fun lostVoiceRetiresInsteadOfFallingBackOrRetrying() {
        val player = reader()!!
        accepts = false
        assertFalse(player.sample(110, 1f, 1f, 0, 1))
        assertFalse(player.sample(850, 1f, 1f, 10, 1))
        assertEquals(1, events.count { it != "stop" })
    }
}

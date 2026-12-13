package com.vortx.android.player

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class PlayerControlLocalizationTest {
    private val style = PlayerTimeLabel.ClockStyle(true, "", "", false)
    private val fixedClock: (Long) -> PlayerTimeLabel.LocalClockTime = { PlayerTimeLabel.LocalClockTime(9, 5) }
    private val words = PlayerTimeLabel.Words(
        template = { key -> when (key) {
            "TOTAL_A11Y", "REMAINING_A11Y" -> "{d} · $key"
            "HOLD_PILL", "HOLD_PILL_A11Y" -> "{s} · $key"
            else -> "{t} · $key"
        } },
        unit = { count, word -> "[$word=$count]" },
    )

    @Test fun injectedWordingReachesEveryClockAndSpeedOutputWithoutChangingTimeMath() {
        val input = PlayerTimeLabel.Input(PlayerTimeLabel.Mode.TOTAL, 0.0, 3661.0, 1.0, 0L,
            listOf(PlayerTimeLabel.Segment("credits", 3600.0)))
        fun label(mode: PlayerTimeLabel.Mode) =
            requireNotNull(PlayerTimeLabel.timeLabel(input.copy(mode = mode), style, fixedClock, words))
        assertEquals("[hour=1] [minute=1] · TOTAL_A11Y", label(PlayerTimeLabel.Mode.TOTAL).accessibility)
        val remaining = input.copy(mode = PlayerTimeLabel.Mode.REMAINING, positionSeconds = 3600.0)
        assertEquals("[minute=1] [second=1] · REMAINING_A11Y",
            PlayerTimeLabel.timeLabel(remaining, style, fixedClock, words)?.accessibility)
        assertEquals("[second=0] · REMAINING_A11Y",
            PlayerTimeLabel.timeLabel(remaining.copy(positionSeconds = 3661.0), style, fixedClock, words)?.accessibility)
        assertEquals(PlayerTimeLabel.LabelText("09:05 · ENDS", "09:05 · ENDS_A11Y",
            "09:05 · CREDITS", "09:05 · CREDITS_A11Y"), label(PlayerTimeLabel.Mode.ENDS_AT))
        assertEquals("09:05 · CLOCK_A11Y", PlayerTimeLabel.clockLabel(0L, style, fixedClock, words).accessibility)
        assertEquals(PlayerTimeLabel.SpokenText("1.5 · HOLD_PILL", "1.5 · HOLD_PILL_A11Y"),
            PlayerTimeLabel.holdPill(1.5, words))
    }

    @Test fun transportButtonsAndCustomActionsDescribeTheSameActualSeeks() {
        val chrome = source("PlayerChrome")
        val transport = chrome.substringAfter("private fun TransportBar(").substringBefore("\n}\n")
        for ((label, step, direction) in listOf(Triple("backLabel", "backStepMs", "back"),
            Triple("forwardLabel", "seekStepMs", "forward"))) {
            assertTrue(transport.contains("val $label = playerCount(R.plurals.player_seek_$direction, ($step / 1000L).toInt())"))
            assertTrue(transport.contains("CustomAccessibilityAction($label)"))
            assertTrue(transport.contains("contentDescription = $label"))
        }
        assertTrue(chrome.contains("choice.episode.season, choice.episode.episode, choice.episode.title"))
        assertTrue(chrome.contains("playerCount(R.plurals.player_queue_count, queueCount)"))
        assertTrue(chrome.contains("playerCount(R.plurals.player_chapter_count, chapters.size)"))
        assertTrue(chrome.contains("playerCount(R.plurals.player_episode_count, episodeChoices.size)"))
        assertTrue(chrome.contains("playerCount(R.plurals.player_quality_count, qualityChoices.size)"))
        assertTrue(chrome.contains("playerCount(R.plurals.player_time_duration_minute, minutes)"))
        val time = source("PlayerTimeChrome")
        assertTrue(time.substringAfter("PlayerTimeLabel.timeLabel(").substringBefore("if (label == null)").contains("playerTimeWords()"))
        assertTrue(time.substringAfter("PlayerTimeLabel.clockLabel(").substringBefore("Text(").contains("playerTimeWords()"))
        assertTrue(source("PlayerGestures").contains("PlayerTimeLabel.holdPill(held, playerTimeWords())"))
    }

    private fun source(name: String) = File("src/main/kotlin/com/vortx/android/player/$name.kt").readText()
}

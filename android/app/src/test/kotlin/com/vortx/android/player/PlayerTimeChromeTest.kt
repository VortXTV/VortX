package com.vortx.android.player

import androidx.compose.ui.graphics.Color
import com.vortx.android.R
import com.vortx.android.player.extras.SkipBand
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * The Android player's time label and clock read the shared PlayerTimeLabel helpers; these are the small pieces in
 * between: milliseconds to the helper's seconds, the credits band, what TalkBack hears, and when the clock ticks.
 */
class PlayerTimeChromeTest {
    private val band = Color.White

    @Test fun `the label input is the player's position, duration and speed in seconds`() {
        val input = PlayerTimeChrome.input(
            mode = PlayerTimeLabel.Mode.REMAINING,
            positionMs = 61_500L,
            durationMs = 3_600_000L,
            rate = 1.5f,
            skipBands = emptyList(),
            nowMs = 1_000L,
        )
        assertEquals(PlayerTimeLabel.Mode.REMAINING, input.mode)
        assertEquals(61.5, requireNotNull(input.positionSeconds), 0.0)
        assertEquals(3_600.0, requireNotNull(input.durationSeconds), 0.0)
        assertEquals(1.5, requireNotNull(input.rate), 0.0)
        assertEquals(1_000L, input.nowMs)
        assertEquals(emptyList<PlayerTimeLabel.Segment>(), input.segments)
    }

    @Test fun `an unknown duration stays unknown, so a live stream keeps its plain time`() {
        val input = PlayerTimeChrome.input(PlayerTimeLabel.Mode.TOTAL, 5_000L, 0L, 1f, emptyList(), 0L)
        assertNull(input.durationSeconds)
        val style = PlayerTimeLabel.ClockStyle(uses24Hour = true, am = "am", pm = "pm", periodBefore = false)
        assertNull(PlayerTimeLabel.timeLabel(input, style) { PlayerTimeLabel.LocalClockTime(0, 0) })
    }

    @Test fun `only a credits band gives Ends at a credits time`() {
        val bands = listOf(
            SkipBand(startSeconds = 30.0, endSeconds = 90.0, color = band, kind = "intro"),
            SkipBand(startSeconds = 2_400.0, endSeconds = 2_520.0, color = band, kind = "credits"),
            SkipBand(startSeconds = 2_500.0, endSeconds = 2_520.0, color = band),
        )
        val input = PlayerTimeChrome.input(PlayerTimeLabel.Mode.ENDS_AT, 0L, 2_520_000L, 1f, bands, 0L)
        assertEquals(
            listOf(PlayerTimeLabel.Segment("intro", 30.0), PlayerTimeLabel.Segment("credits", 2_400.0)),
            input.segments,
        )
    }

    @Test fun `TalkBack hears the time and, when there is one, when the credits start`() {
        val plain = PlayerTimeLabel.LabelText("-42:10", "Time left 42 minutes 10 seconds", null, null)
        assertEquals("Time left 42 minutes 10 seconds", PlayerTimeChrome.spoken(plain))
        val ends = PlayerTimeLabel.LabelText("Ends 22:41", "Ends at 22:41", "Credits 22:35", "Credits start at 22:35")
        assertEquals("Ends at 22:41. Credits start at 22:35", PlayerTimeChrome.spoken(ends))
    }

    @Test fun `the clock ticks on the next whole period, never straight away`() {
        assertEquals(1_000L, PlayerTimeChrome.tickDelayMs(nowMs = 5_000L, periodMs = 1_000L))
        assertEquals(250L, PlayerTimeChrome.tickDelayMs(nowMs = 5_750L, periodMs = 1_000L))
        assertEquals(1L, PlayerTimeChrome.tickDelayMs(nowMs = 119_999L, periodMs = 60_000L))
        assertEquals(60_000L, PlayerTimeChrome.tickDelayMs(nowMs = 120_000L, periodMs = 60_000L))
    }

    @Test fun `Ends at moves with the wall clock, so only it and the clock need a tick`() {
        assertEquals(1_000L, PlayerTimeChrome.labelTickMs(PlayerTimeLabel.Mode.ENDS_AT))
        assertNull(PlayerTimeChrome.labelTickMs(PlayerTimeLabel.Mode.TOTAL))
        assertNull(PlayerTimeChrome.labelTickMs(PlayerTimeLabel.Mode.REMAINING))
        assertEquals(60_000L, PlayerTimeChrome.CLOCK_TICK_MS)
    }

    @Test fun `each mode names itself from its own string`() {
        assertEquals(R.string.player_time_mode_total, PlayerTimeChrome.modeNameRes(PlayerTimeLabel.Mode.TOTAL))
        assertEquals(R.string.player_time_mode_remaining, PlayerTimeChrome.modeNameRes(PlayerTimeLabel.Mode.REMAINING))
        assertEquals(R.string.player_time_mode_ends_at, PlayerTimeChrome.modeNameRes(PlayerTimeLabel.Mode.ENDS_AT))
    }

    @Test fun `the hold speed choices read as the pill does`() {
        assertEquals(
            listOf("1.5" to "1.5x", "2.0" to "2x", "2.5" to "2.5x", "3.0" to "3x"),
            PlayerTimeChrome.holdSpeedOptions(),
        )
    }
}

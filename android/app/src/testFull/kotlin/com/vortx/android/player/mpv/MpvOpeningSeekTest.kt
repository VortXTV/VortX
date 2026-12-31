package com.vortx.android.player.mpv

import com.vortx.android.model.Playable
import com.vortx.android.player.ManualEpisodeResume
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.player.PlaybackSeekReceipt
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.PlayerProgressSnapshot
import com.vortx.android.player.PlayerProgressTimeline
import com.vortx.android.player.PlayerState
import com.vortx.android.player.openingResumeProtection
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class MpvOpeningSeekTest {
    private val file = Playable("https://example.invalid/episode", "Episode", startPositionMs = 400_000L)

    @Test fun aPictureBeforeDurationDoesNotReplaceTheUnissuedManualResumePoint() {
        val state = PlayerState(positionMs = 1_000L, startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
        val opening = ManualEpisodeResume(file.startPositionMs)
        opening.observe(Any(), state) { error("No duration yet") }
        assertEquals(410_000L, opening.deferredSeekBy(state, 10_000L))
        assertNull(ManualEpisodeResume.protectOnly(file.startPositionMs).deferredSeekBy(state, 10_000L))
        assertNull(ManualEpisodeResume.engineStart(file.startPositionMs).deferredSeekBy(state, 10_000L))
        opening.receiverPosition(1_000L)
        assertNull(opening.deferredSeekBy(state, 10_000L))
    }

    @Test fun relativePressUsesTheSavedSpotOnlyUntilACommandTakesOver() {
        val cold = PlayerState(durationMs = 700_000)
        assertEquals(390_000L, cold.mpvAbsoluteSeekMs(-10_000L, true, file.startPositionMs))
        assertEquals(410_000L, cold.mpvAbsoluteSeekMs(10_000L, true, file.startPositionMs))
        assertEquals(0L, cold.mpvAbsoluteSeekMs(Long.MIN_VALUE, true, file.startPositionMs))
        assertEquals(700_000L, cold.mpvAbsoluteSeekMs(Long.MAX_VALUE, true, file.startPositionMs))
        assertEquals(410_000L, cold.copy(durationMs = 0).mpvAbsoluteSeekMs(10_000L, true, file.startPositionMs))
        assertNull(cold.mpvAbsoluteSeekMs(10_000L, true, 0L))
        val waiting = cold.copy(seekPending = true, seekTargetMs = 230_000L)
        assertEquals(240_000L, waiting.mpvAbsoluteSeekMs(10_000L, true, file.startPositionMs))
        assertEquals(0L, waiting.mpvAbsoluteSeekMs(0L, false, file.startPositionMs))
        assertEquals(190_000L, waiting.mpvAbsoluteSeekMs(190_000L, false, file.startPositionMs))
        assertEquals(390_000L, ManualEpisodeResume(file.startPositionMs).deferredSeekBy(cold, -10_000L))
        assertNull(ManualEpisodeResume.protectOnly(file.startPositionMs).deferredSeekBy(cold, -10_000L))
    }

    @Test fun theFirstPictureAndAnUnrelatedRestartCannotReplaceHistoryBeforeLanding() {
        fun check(expected: Long, vararg presses: Pair<Long, Boolean>) {
            val receipt = PlaybackSeekReceipt()
            val load = receipt.reset()
            var state = PlayerState(seekLoad = load, seekRevision = load, durationMs = 700_000L,
                startupEvidence = PlaybackStartupEvidence.AWAITING)
            val writes = mutableListOf<PlayerProgressSnapshot>()
            val opening = requireNotNull(file.openingResumeProtection())
            val history = PlayerProgressTimeline("one", PlaybackOwnerToken(), { true }, { _, _ -> true },
                { writes += it }, { state }).also { it.episodeResume = opening }
            val engine = Any()
            fun tick() {
                history.resumeEpisode(state, engine) { error("the engine owns the opening seek") }
                history.local(state.positionMs, state.durationMs)
                history.exit(state, file, viewerExit = true)
            }
            var saved = file.startPositionMs
            for ((amount, relative) in presses) {
                val before = state
                val target = requireNotNull(before.mpvAbsoluteSeekMs(amount, relative, saved))
                state = before.copy(seekRevision = receipt.begin(), seekPending = true, seekTargetMs = target)
                saved = 0L
                opening.viewerSeek(before, state, target)
                tick()
                assertTrue(writes.isEmpty())
            }
            assertEquals(expected, state.seekTargetMs)
            assertEquals(expected, opening.protectedPositionMs)
            receipt.mpvRestart(state)
            assertFalse(receipt.needsMpvClock(state))
            receipt.moving(state)
            receipt.mpvRestart(state)
            assertTrue(receipt.needsMpvClock(state))
            state = state.copy(seekPending = false, seekTargetMs = null,
                startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
            if (expected > 0L) {
                for (stale in listOf(0L, 1_000L, 6_000L, 11_000L)) {
                    state = state.copy(positionMs = stale, seekLandingMs = 0L)
                    tick()
                    assertTrue(writes.isEmpty())
                    assertEquals(expected, opening.protectedPositionMs)
                    assertEquals(expected + 10_000L, opening.deferredSeekBy(state, 10_000L))
                    assertEquals((expected - 10_000L).coerceAtLeast(0L), opening.deferredSeekBy(state, -10_000L))
                    assertNull(opening.deferredSeekBy(state.copy(seekPending = true), 10_000L))
                }
            }
            state = state.copy(positionMs = expected, seekLandingMs = expected)
            tick()
            assertFalse(opening.protecting)
            assertEquals(listOf(expected), writes.map { it.positionMs })
        }
        check(390_000L, -10_000L to true)
        check(410_000L, 10_000L to true)
        check(420_000L, 10_000L to true, 10_000L to true)
        check(380_000L, -10_000L to true, -10_000L to true)
        check(400_000L, -10_000L to true, 10_000L to true)
        check(180_000L, 180_000L to false)
        check(170_000L, 180_000L to false, -10_000L to true)
        check(0L, 10_000L to true, 0L to false)
    }
}

package com.vortx.android.player

import com.vortx.android.cast.CastConfirmedProgress
import com.vortx.android.model.*
import com.vortx.android.ui.components.episodeRailPageIndex
import com.vortx.android.ui.components.episodeRailTargetIndex
import org.junit.Assert.*
import org.junit.Test

class PlayerRecoveryParityTest {
    private val outgoing = Playable("https://fixture.invalid/old.mkv", "Old")
    private val target = Episode("opaque-next", "Next", 2, 4)
    private val source = StreamSource("source-a", "Fixture", "Fixture")
    private val prefs = TrackPreferences(listOf("en"), listOf("en"), TrackPreferences.ForcedPolicy.OFF, emptyList())
    private fun resolved(gate: PlayerSourceSwitchCommitGate = PlayerSourceSwitchCommitGate(), rejected: () -> Unit = {}) =
        PlayerSourceSwitchResolution(Playable("https://fixture.invalid/new.mkv", "New"), source, gate, { true }, {}, rejected)

    @Test fun `failed episode and rejected commit retain exact target through retry without changing healthy mount`() {
        val initial = PlayerSourceSwitchState(1, outgoing, source)
        val requested = beginPlayerEpisodeSwitch(initial, target, PlayerSourceSwitchAuthority(1, 1))
        val pending = requireNotNull(requested.pendingEpisodeSwitch)
        val failure = completePlayerEpisodeSwitch(requested, pending, Result.failure(IllegalStateException("offline")))
        val failed = applyPlayerEpisodeSwitchCompletion(requested, pending, failure) { true }
        assertEquals(target, failed.failedEpisode); assertSame(outgoing, failed.playable); assertEquals(0L, failed.revision)
        val retry = beginPlayerEpisodeSwitch(failed, requireNotNull(failed.failedEpisode), PlayerSourceSwitchAuthority(1, 2))
        assertEquals(target.id, retry.pendingEpisodeSwitch?.episode?.id); assertEquals(target, retry.failedEpisode)
        val retryPending = requireNotNull(retry.pendingEpisodeSwitch)
        val gate = PlayerSourceSwitchCommitGate().also { it.invalidate() }; var rolledBack = false
        val success = completePlayerEpisodeSwitch(retry, retryPending, Result.success(resolved(gate) { rolledBack = true }))
        val rejected = applyPlayerEpisodeSwitchCompletion(retry, retryPending, success) { true }
        assertTrue(rolledBack); assertEquals(target, rejected.failedEpisode); assertSame(outgoing, rejected.playable)
        val acceptedRequest = beginPlayerEpisodeSwitch(rejected, target, PlayerSourceSwitchAuthority(1, 3))
        val acceptedPending = requireNotNull(acceptedRequest.pendingEpisodeSwitch)
        val accepted = applyPlayerEpisodeSwitchCompletion(acceptedRequest, acceptedPending,
            completePlayerEpisodeSwitch(acceptedRequest, acceptedPending, Result.success(resolved()))) { true }
        assertNull(accepted.failedEpisode); assertEquals(1L, accepted.revision)
    }

    @Test fun `A B A failed completion cannot restore old target or publish into newer request`() {
        val original = PlayerSourceSwitchState(1, outgoing, source)
        val first = beginPlayerEpisodeSwitch(original, target, PlayerSourceSwitchAuthority(1, 1))
        val oldPending = requireNotNull(first.pendingEpisodeSwitch)
        val b = beginPlayerEpisodeSwitch(first, target.copy(id = "opaque-other"), PlayerSourceSwitchAuthority(1, 2))
        val aAgain = beginPlayerEpisodeSwitch(b, target, PlayerSourceSwitchAuthority(1, 3))
        val late = completePlayerEpisodeSwitch(first, oldPending, Result.failure(IllegalStateException("late")))
        assertSame(aAgain, applyPlayerEpisodeSwitchCompletion(aAgain, oldPending, late) { true })
        assertSame(aAgain, applyPlayerEpisodeSwitchCompletion(aAgain, requireNotNull(aAgain.pendingEpisodeSwitch),
            completePlayerEpisodeSwitch(aAgain, requireNotNull(aAgain.pendingEpisodeSwitch), Result.success(resolved()))) { false })
    }

    @Test fun `labelled French only file rejects automatic English but unknown and manual choices are preserved`() {
        val french = listOf(PlayerTrack(1, lang = "fr", title = "French"))
        assertTrue(knownWrongAutomaticAudio(french, prefs, false))
        assertFalse(knownWrongAutomaticAudio(french, prefs, false, manualAudio = true))
        assertFalse(knownWrongAutomaticAudio(french, prefs, false, manualSource = true))
        assertFalse(knownWrongAutomaticAudio(emptyList(), prefs, false))
        assertFalse(knownWrongAutomaticAudio(french + PlayerTrack(2, title = "Unknown", lang = null), prefs, false))
        assertFalse(knownWrongAutomaticAudio(french + PlayerTrack(2, title = "English", lang = "eng"), prefs, false))
        assertFalse(knownWrongAutomaticAudio(listOf(PlayerTrack(1, title = "Unknown", lang = "und")), prefs, false))
        assertFalse(knownWrongAutomaticAudio(listOf(PlayerTrack(1, title = "Unknown", lang = "zzz")), prefs, false))
    }

    @Test fun `automatic audio alternates are three total sources and cannot revisit ABA source`() {
        val b = source.copy(id = "source-b"); val c = source.copy(id = "source-c"); val d = source.copy(id = "source-d")
        val ledger = AutomaticAudioAlternates()
        assertEquals(b, ledger.next(source, listOf(source, b, c)))
        assertEquals(c, ledger.next(b, listOf(source, b, c)))
        assertNull(ledger.next(c, listOf(source, b, c, d)))
        val initial = PlayerSourceSwitchState(1, outgoing, source)
        val auto = beginPlayerSourceSwitch(initial, b, PlayerSourceSwitchAuthority(1, 1), automatic = true)
        val manual = beginPlayerSourceSwitch(initial, b, PlayerSourceSwitchAuthority(1, 2))
        assertFalse(completePlayerSourceSwitch(auto, auto.pendingSwitch!!, Result.success(resolved()), 0).state.playable.userForcedSource)
        assertTrue(completePlayerSourceSwitch(manual, manual.pendingSwitch!!, Result.success(resolved()), 0).state.playable.userForcedSource)
    }

    @Test fun `tiny cast duration cannot report a near end ratio including short metadata and manual file`() {
        assertFalse(canReportPlayerProgress(outgoing, 1_000, 1_000))
        assertFalse(canReportPlayerProgress(outgoing.copy(expectedDurationMs = 300_000), 1_000, 1_000))
        assertFalse(canReportPlayerProgress(outgoing.copy(userForcedSource = true), 1_000, 1_000))
        assertFalse(canReportPlayerProgress(outgoing.copy(isTrailer = true), 60_000, 120_000))
        assertTrue(canReportPlayerProgress(outgoing, 1_000, 2_700_000))
        assertTrue(canReportPlayerProgress(outgoing.copy(expectedDurationMs = 300_000), 1_000, 300_000))
    }

    @Test fun `thirty second error clip cannot report or complete around ten minute runtime`() {
        val clip = 30_016L
        for (expected in listOf(0L, 600_000L, 601_000L, 605_000L, 660_000L, 7_200_000L)) {
            val playable = outgoing.copy(expectedDurationMs = expected, userForcedSource = true)
            assertTrue(isJunkPlayerDuration(clip, playable))
            assertTrue(isJunkPlayerEof(clip, clip, playable))
            assertFalse(canReportPlayerProgress(playable, clip, clip))
        }
    }

    @Test fun `a late cut still rejects the end with or without catalogue runtime or manual selection`() {
        for (expected in listOf(0L, 2_700_000L, 2_400_000L)) {
            for (forced in listOf(false, true)) {
                val playable = outgoing.copy(expectedDurationMs = expected, userForcedSource = forced)
                assertTrue(isJunkPlayerEof(2_610_000L, 2_700_000L, playable))
                assertFalse(isJunkPlayerEof(2_699_000L, 2_700_000L, playable))
            }
        }
    }

    @Test fun `a forced or automatic early end cannot publish a watched ratio but Back and a real finish still can`() {
        val cut = PlayerState(positionMs = 2_610_000L, durationMs = 2_700_000L, hasEnded = true)
        for (forced in listOf(false, true)) {
            val playable = outgoing.copy(userForcedSource = forced)
            val writes = mutableListOf<PlayerProgressSnapshot>()
            val timeline = PlayerProgressTimeline("local", PlaybackOwnerToken(), { true },
                { pos, dur -> canReportPlayerProgress(playable, pos, dur) }, { writes.add(it) })
            timeline.exit(cut, playable, viewerExit = true)
            assertTrue(writes.isEmpty())
            assertEquals(0.0, requireNotNull(timeline.scrobbleStopProgress(rejected = false)), 0.0)
            val back = cut.copy(hasEnded = false)
            timeline.exit(back, playable, viewerExit = true)
            assertEquals(back.positionMs, writes.single().positionMs)
            assertEquals(96.6667, requireNotNull(timeline.scrobbleStopProgress(rejected = false)), 0.0001)
            val end = cut.copy(positionMs = cut.durationMs)
            timeline.finish(end.positionMs, end.durationMs)
            assertEquals(end.positionMs, writes.last().positionMs)
            assertEquals(100.0, requireNotNull(timeline.scrobbleStopProgress(rejected = false)), 0.0)
            assertEquals(0.0, requireNotNull(timeline.scrobbleStopProgress(rejected = true)), 0.0)
        }
    }

    @Test fun `a rejected local end still flushes the protected Cast position`() {
        val playable = outgoing.copy(userForcedSource = true)
        val writes = mutableListOf<PlayerProgressSnapshot>()
        val timeline = PlayerProgressTimeline("owner", PlaybackOwnerToken(), { true },
            { pos, dur -> canReportPlayerProgress(playable, pos, dur) }, { writes.add(it) })
        val remote = CastConfirmedProgress("owner", 1_200_000L, 2_700_000L)
        timeline.remote(remote, active = true, resumePositionMs = null)
        timeline.remote(remote, active = false, resumePositionMs = remote.positionMs)
        val s = PlayerState(positionMs = 2_610_000L, durationMs = 2_700_000L, hasEnded = true)
        timeline.exit(s, playable)
        assertEquals(PlayerProgressSnapshot("owner", remote.positionMs, remote.durationMs), writes.single())
    }

    @Test fun `decoder tail matches Apple at both clamps and the millisecond boundary`() {
        for ((duration, tail) in listOf(
            10_000L to 2_000L, 100_000L to 2_000L, 1_320_000L to 13_200L,
            1_320_099L to 13_200L, 10_000_000L to 30_000L,
        )) {
            val playable = outgoing.copy(expectedDurationMs = duration)
            assertFalse("within tail at $duration", isJunkPlayerEof(duration - tail, duration, playable))
            assertTrue("before tail at $duration", isJunkPlayerEof(duration - tail - 1L, duration, playable))
        }
    }

    @Test fun `a plausible shorter cut uses its own end rather than the catalogue runtime`() {
        val playable = outgoing.copy(expectedDurationMs = 2_700_000L)
        assertFalse(isJunkPlayerEof(2_376_000L, 2_400_000L, playable))
        assertTrue(isJunkPlayerEof(2_375_999L, 2_400_000L, playable))
    }

    @Test fun `live and trailers bypass the tail while an unknown duration keeps the junk check`() {
        for (special in listOf(outgoing.copy(isLive = true), outgoing.copy(isTrailer = true))) {
            assertFalse(isJunkPlayerDuration(30_000L, special))
            assertFalse(isJunkPlayerEof(1_000L, 30_000L, special))
            assertFalse(isJunkPlayerEof(1_000L, 1_320_000L, special))
            assertFalse(canReportPlayerProgress(special, 29_000L, 30_000L))
        }
        val playable = outgoing.copy(expectedDurationMs = 2_700_000L)
        assertTrue(isJunkPlayerEof(10_000L, 0L, playable))
        assertFalse(isJunkPlayerEof(2_610_000L, 0L, playable))
        assertFalse(isJunkPlayerEof(2_610_000L, 0L, outgoing))
    }

    @Test fun `duration clears cannot hide a cut and a new file inherits no evidence`() {
        val playing = PlayerState(positionMs = 2_610_000L, durationMs = 2_700_000L)
        for (clear in listOf(0L, -1L, Long.MIN_VALUE + 1L)) {
            val end = playing.observedDurationMs(clear)
            assertEquals(2_700_000L, end)
            assertTrue(isJunkPlayerEof(playing.positionMs, end, outgoing))
            assertEquals(0L, freshPlayerStateForLoad().observedDurationMs(clear))
        }
        assertEquals(2_620_000L, playing.observedDurationMs(2_620_000L))
    }

    @Test fun `matching short film and shorter legitimate cut can still complete`() {
        val shortFilm = outgoing.copy(expectedDurationMs = 30_000L)
        val cut = outgoing.copy(expectedDurationMs = 605_000L)
        for ((playable, duration) in listOf(shortFilm to 30_016L, cut to 480_000L)) {
            assertFalse(isJunkPlayerDuration(duration, playable))
            assertFalse(isJunkPlayerEof(duration, duration, playable))
            assertTrue(canReportPlayerProgress(playable, duration, duration))
        }
    }

    @Test fun `episode rails restore opaque current target and clamp page boundaries`() {
        val ids = List(100) { "opaque-$it" }
        assertEquals(87, episodeRailTargetIndex(ids, "opaque-87")); assertNull(episodeRailTargetIndex(ids, "missing"))
        assertEquals(92, episodeRailPageIndex(87, 5, 100, true)); assertEquals(82, episodeRailPageIndex(87, 5, 100, false))
        assertEquals(0, episodeRailPageIndex(0, 0, 100, false)); assertEquals(99, episodeRailPageIndex(99, 5, 100, true))
        assertEquals(0, episodeRailPageIndex(5, 5, 0, true))
    }
}

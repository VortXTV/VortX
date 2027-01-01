package com.vortx.android.player.mpv

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class MpvKeptOpenPositionTest {
    private val player = File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()

    @Test fun `invalid samples are never progress even during an authorised seek`() {
        val guard = MpvKeptOpenPositionPolicy()
        fun rejectInvalid() {
            for (position in listOf(-0.001, Double.NaN, Double.POSITIVE_INFINITY, Double.NEGATIVE_INFINITY)) {
                for (settled in listOf(false, true)) {
                    assertFalse("$position, settled=$settled", guard.delivers(position, null, settled))
                }
            }
        }
        rejectInvalid()
        guard.commandAccepted()
        rejectInvalid()
        guard.observeSeek()
        rejectInvalid()
        guard.observeSeek()
        rejectInvalid()
        guard.observeRestart(settled = true)
        rejectInvalid()
        assertTrue(guard.delivers(0.0, null, settled = true))
    }

    @Test fun `a missing native duration still uses the last observation for the file`() {
        val filter = player.substringAfter("private fun deliversKeptOpenPosition(").substringBefore("\n    }\n")
        assertTrue("keep the known duration when the native read is missing", filter.contains("_state.value.durationMs"))
    }

    @Test fun `the unarmed path also rejects invalid samples`() {
        val filter = player.substringAfter("private fun deliversKeptOpenPosition(").substringBefore("\n    }\n")
        assertTrue("invalid samples must also be dropped on unarmed files",
            filter.indexOf("validPosition(seconds)") in 0 until filter.indexOf("prefetchHandoff.armed == null"))
    }

    @Test fun `clock events are admitted and published in the load transaction`() {
        for ((first, next) in listOf(
            "PROP_TIME_POS ->" to "PROP_DURATION ->",
            "PROP_DURATION ->" to "PROP_DEMUXER_CACHE_TIME ->",
            "MPVLib.Event.SEEK ->" to "MPVLib.Event.PLAYBACK_RESTART ->",
            "MPVLib.Event.PLAYBACK_RESTART ->" to "MPVLib.Event.FILE_LOADED ->"
        )) {
            val event = player.substringAfter(first).substringBefore(next)
            assertTrue("reject stale events before $first", event.contains("withPlaybackClock"))
        }
        val gate = player.substringAfter("fun withPlaybackClock(").substringBefore("\n    }\n")
        assertTrue(gate.contains("synchronized(subtitleGenerationGate)"))
        assertTrue(gate.contains("metadataLoadIdentity.acceptsClock("))
        val load = player.substringAfter("override fun load(playable: Playable) = load(playable, null)", "")
            .substringAfter("private fun load(playable: Playable, check: MpvEndCheck?) {", "")
        assertTrue("the fallback cannot cross a same-URL load",
            load.indexOf("durationMs = 0L") in 0 until load.indexOf("val metadataEntryID"))
        assertTrue("prepare the resume before the first restart can arrive",
            load.indexOf("pendingResumeSeekMs =") in 0 until load.indexOf("val metadataEntryID"))
    }

    @Test fun `redirects keep the clock for inserted entries only`() {
        val terminal = player.substringAfter("override fun eventTerminal(event: MpvTerminalEvent)")
            .substringBefore("val origin = finalTransportOrigin")
        assertTrue("a redirect is part of the current load", terminal.contains("metadataLoadIdentity.redirected("))
        val start = player.substringAfter("override fun eventStartFile(entryID: Long)").substringBefore("loadTimingLedger.startFile")
        assertTrue("unexpected prefetch must not become clock authority", start.contains("if (unexpectedPrefetch)"))
    }

    @Test fun `overflow can recheck the live playing entry under the clock gate`() {
        val gate = player.substringAfter("fun withPlaybackClock(").substringBefore("\n    }\n")
        assertTrue("a stale clock cannot be restored by another queued sample", gate.contains("currentPlayingEntryID()"))
    }

    @Test fun `unarmed clock follows proven redirect hops without admitting child metadata`() {
        val load = MpvMetadataLoadIdentity()
        load.begin(1)
        load.commandReturned(1, 41)
        load.started(41)
        load.loaded()
        assertTrue(load.acceptsClock(1))
        load.redirected(41, 42, 1)
        assertFalse(load.acceptsClock(1))
        load.started(42)
        assertTrue(load.acceptsClock(1))
        load.loaded()
        assertEquals(null, load.capture(1, 42))
        load.redirected(42, 43, 1)
        load.started(43)
        assertTrue(load.acceptsClock(1))
        load.ended()
        assertFalse(load.acceptsClock(1))
    }

    @Test fun `redirects cannot assign the clock to an unrelated prefetch or a replacement`() {
        val load = MpvMetadataLoadIdentity()
        load.begin(1)
        load.commandReturned(1, 41)
        load.started(41)
        load.redirected(40, 99, 1)
        load.started(99)
        assertFalse(load.acceptsClock(1))
        load.started(41)
        load.redirected(41, 42, 1)
        load.started(99)
        assertFalse(load.acceptsClock(1))
        load.begin(2)
        load.commandReturned(2, 50)
        load.redirected(41, 42, 1)
        load.started(42)
        assertFalse(load.acceptsClock(2))
        load.started(50)
        assertTrue(load.acceptsClock(2))
        load.redirected(50, 51, 0)
        load.started(51)
        assertFalse(load.acceptsClock(2))
    }

    @Test fun `only a current native reading can restore the overflowed clock`() {
        val load = MpvMetadataLoadIdentity()
        load.begin(1)
        load.commandReturned(1, 41)
        load.started(41)
        load.loaded()
        load.queueOverflow()
        assertFalse(load.acceptsClock(1) { null })
        assertFalse(load.acceptsClock(1) { 99 })
        assertFalse(load.acceptsClock(2) { 41 })
        assertTrue(load.acceptsClock(1) { 41 })
        assertTrue(load.acceptsClock(1))
        load.loaded()
        assertEquals(null, load.capture(1, 41))
        load.redirected(41, 42, 1)
        load.started(42)
        load.queueOverflow()
        assertFalse(load.acceptsClock(1) { 41 })
        assertTrue(load.acceptsClock(1) { 42 })
        load.ended()
        load.queueOverflow()
        assertFalse(load.acceptsClock(1) { 42 })
    }

    @Test fun `overflow before redirect requires the matching parent and fresh child evidence`() {
        val load = MpvMetadataLoadIdentity()
        load.begin(1)
        load.commandReturned(1, 41)
        load.started(41)
        load.queueOverflow()
        load.redirected(99, 100, 1)
        load.started(100)
        assertFalse(load.acceptsClock(1) { 100 })
        load.redirected(41, 42, 1)
        load.started(42)
        assertFalse(load.acceptsClock(1))
        assertFalse(load.acceptsClock(1) { 41 })
        assertFalse(load.acceptsClock(1) { 99 })
        assertTrue(load.acceptsClock(1) { 42 })
        load.loaded()
        assertEquals(null, load.capture(1, 42))
        load.begin(2)
        load.commandReturned(2, 51)
        load.queueOverflow()
        load.redirected(42, 43, 1)
        load.started(43)
        assertFalse(load.acceptsClock(2) { 43 })
        assertTrue(load.acceptsClock(2) { 51 })
    }

    @Test fun `an old stop after overflow requires both replacement start and native confirmation`() {
        val load = MpvMetadataLoadIdentity()
        load.begin(1)
        load.commandReturned(1, 51)
        load.started(51)
        load.begin(2)
        load.commandReturned(2, 52)
        load.queueOverflow()
        load.ended() // queued STOP for 51, before 52 starts
        assertFalse(load.acceptsClock(2) { 52 })
        load.queueOverflow()
        assertFalse(load.acceptsClock(2) { 52 })
        load.started(51)
        assertFalse(load.acceptsClock(2) { 51 })
        load.started(52)
        assertFalse(load.acceptsClock(2))
        assertFalse(load.acceptsClock(2) { 51 })
        assertTrue(load.acceptsClock(2) { 52 })
        load.loaded()
        assertEquals(null, load.capture(2, 52))
    }

    @Test fun `a stopped or retired clock cannot be restored by a repeated start and overflow`() {
        for (confirmation in listOf("start first", "command first", "native read")) {
            val load = MpvMetadataLoadIdentity()
            load.begin(1)
            if (confirmation == "start first") load.started(51)
            load.commandReturned(1, 51)
            if (confirmation == "command first") load.started(51)
            if (confirmation == "native read") {
                load.queueOverflow()
                assertTrue(load.acceptsClock(1) { 51 })
            }
            load.queueOverflow()
            load.ended()
            load.queueOverflow()
            load.started(51)
            assertFalse(load.acceptsClock(1) { 51 })
            load.begin(2)
            load.commandReturned(2, 52)
            load.queueOverflow()
            load.ended()
            load.retire()
            load.started(52)
            assertFalse(load.acceptsClock(2) { 52 })
            load.begin(3)
            load.started(52)
            assertFalse(load.acceptsClock(3) { 52 })
        }
    }

    @Test fun `position guard runs before progress and even the resume watchdog`() {
        val timePos = player.substringAfter("PROP_TIME_POS -> {").substringBefore("PROP_DURATION ->")
        val guard = timePos.indexOf("if (!deliversKeptOpenPosition(value)) return")
        assertTrue("a synthetic end must never mark playback started", guard >= 0 && guard < timePos.indexOf("playbackStarted = true"))
        assertTrue(guard < timePos.indexOf("consumePendingResumeSeek()"))
        assertTrue(guard < timePos.indexOf("_state.update"))
        val filter = player.substringAfter("private fun deliversKeptOpenPosition(").substringBefore("\n    }\n")
        assertTrue(filter.contains("prefetchHandoff.keepsOpen("))
        assertTrue(filter.contains("mpv.getPropertyDouble(PROP_DURATION)"))
        assertTrue(filter.contains("keptOpenPosition.delivers("))
    }

    @Test fun `a missing seek releases pending only under the same playback clock and never proves input end`() {
        val issue = player.substringAfter("private fun issueSeek(").substringBefore("private fun settleSeek(")
        assertTrue(issue.indexOf("val revision = seekReceipt.begin()") in 0 until issue.indexOf("delay(4_000L)"))
        val timeout = issue.substringAfter("delay(4_000L)")
        assertTrue(timeout.indexOf("withPlaybackClock") in 0 until timeout.indexOf("seekReceipt.expireMpvSeek("))
        assertTrue("keptOpenPosition.reset()" in timeout)
        assertFalse("settledSeek(" in timeout)
        val seek = player.substringAfter("MPVLib.Event.SEEK ->").substringBefore("MPVLib.Event.PLAYBACK_RESTART ->")
        assertTrue("pendingSeekCheck?.cancel()" in seek)
        val load = player.substringAfter("override fun load(playable: Playable)")
        assertTrue(load.indexOf("pendingSeekCheck?.cancel()") in 0 until load.indexOf("seekReceipt.reset()"))
    }

    @Test fun `app seeks and native events share the guard for one load`() {
        assertTrue(player.contains("MPVLib.Event.SEEK ->"))
        assertTrue(player.contains("keptOpenPosition.observeSeek()"))
        val restart = player.substringAfter("MPVLib.Event.PLAYBACK_RESTART -> {").substringBefore("MPVLib.Event.FILE_LOADED ->")
        assertTrue(restart.contains("keptOpenPosition.observeRestart("))
        val load = player.substringAfter("override fun load(playable: Playable) = load(playable, null)", "")
            .substringAfter("private fun load(playable: Playable, check: MpvEndCheck?) {", "")
            .substringBefore("val metadataEntryID")
        assertTrue(load.contains("keptOpenPosition.reset()"))
        for (method in listOf("consumePendingResumeSeek()", "seekTo(positionMs: Long)", "seekBy(deltaMs: Long)")) {
            val body = player.substringAfter("fun $method {").substringBefore("\n    }\n")
            assertTrue(method, body.contains("issueSeek("))
        }
        assertFalse(player.contains("mpv.command(arrayOf(\"seek\""))
        val issue = player.substringAfter("private fun issueSeek(").substringBefore("\n    }\n")
        assertTrue(issue.contains("synchronized(prefetchLock)"))
        assertTrue(issue.contains("if (mpv.seek(") && issue.contains("keptOpenPosition.commandAccepted()"))
    }

    @Test fun `an uncached skip past a cut cannot make a kept-open episode look watched`() {
        for (restarted in listOf(false, true)) {
            val guard = MpvKeptOpenPositionPolicy()
            var progress = 2_580.0
            fun sample(seconds: Double, settled: Boolean) {
                if (guard.delivers(seconds, 2_700.0, settled)) progress = seconds
            }
            guard.commandAccepted()
            guard.observeSeek()
            sample(2_610.0, settled = false)
            guard.observeRestart(settled = true)
            guard.observeSeek() // mpv has no frame left and seeks to the declared duration itself.
            if (restarted) guard.observeRestart(settled = true)
            sample(2_700.0, settled = restarted)
            assertEquals(2_610.0, progress, 0.0)
        }
    }

    @Test fun `a native seek needs a clean restart as well as fresh settled flags`() {
        val guard = MpvKeptOpenPositionPolicy()
        assertFalse(guard.delivers(101.0, 200.0, settled = false))
        guard.observeSeek()
        assertFalse(guard.delivers(101.0, 200.0, settled = true))
        guard.observeRestart(settled = false)
        assertFalse(guard.delivers(101.0, 200.0, settled = true))
        guard.observeRestart(settled = true)
        assertFalse(guard.delivers(101.0, 200.0, settled = false))
        assertTrue(guard.delivers(101.0, 200.0, settled = true))
    }

    @Test fun `the final half-second is excluded exactly and unknown durations remain playable`() {
        val guard = MpvKeptOpenPositionPolicy()
        assertTrue(guard.delivers(2_699.499, 2_700.0, settled = true))
        for (sample in listOf(2_699.5, 2_699.6, 2_700.0, 2_701.0)) {
            assertFalse(guard.delivers(sample, 2_700.0, settled = true))
        }
        for (duration in listOf(null, Double.NaN, Double.POSITIVE_INFINITY, 0.0, -1.0)) {
            assertTrue(guard.delivers(2_700.0, duration, settled = true))
            assertFalse(guard.delivers(2_700.0, duration, settled = false))
        }
    }

    @Test fun `queued end after native restart uses same-load duration when the live reading vanishes`() {
        val guard = MpvKeptOpenPositionPolicy()
        guard.observeSeek()
        guard.observeRestart(settled = true)
        for (duration in listOf(null, 0.0, -1.0, Double.NaN, Double.POSITIVE_INFINITY, Double.NEGATIVE_INFINITY)) {
            assertFalse(guard.delivers(2_700.0, duration, settled = true, knownDurationMs = 2_700_000))
            assertFalse(guard.delivers(2_699.5, duration, settled = true, knownDurationMs = 2_700_000))
            assertTrue(guard.delivers(2_699.499, duration, settled = true, knownDurationMs = 2_700_000))
            assertTrue(guard.delivers(2_700.0, duration, settled = true, knownDurationMs = 0))
        }
        assertTrue(guard.delivers(2_700.0, 3_000.0, settled = true, knownDurationMs = 2_700_000))
        guard.commandAccepted()
        assertTrue(guard.delivers(2_700.0, null, settled = false, knownDurationMs = 2_700_000))
    }

    @Test fun `a queued duration and seek cannot pollute a replacement with unknown duration`() {
        val load = MpvMetadataLoadIdentity()
        val guard = MpvKeptOpenPositionPolicy()
        var durationMs = 0L
        load.begin(1)
        load.commandReturned(1, 41)
        load.started(41)
        if (load.acceptsClock(1)) durationMs = 2_700_000L
        assertEquals(2_700_000L, durationMs)
        load.begin(2)
        guard.reset()
        durationMs = 0L
        fun delayedEvents() {
            if (load.acceptsClock(2)) {
                durationMs = 2_700_000L
                guard.observeSeek()
            }
        }
        delayedEvents()
        load.commandReturned(2, 42)
        delayedEvents()
        load.started(41)
        delayedEvents()
        assertFalse(load.acceptsClock(1))
        load.started(42)
        assertTrue(load.acceptsClock(2))
        assertEquals(0L, durationMs)
        assertTrue(guard.delivers(2_700.0, null, settled = true, knownDurationMs = durationMs))
        load.ended()
        assertFalse(load.acceptsClock(2))
    }

    @Test fun `early starts require a matching receipt and recovery never grants metadata`() {
        val command = player.substringAfter("val previousEntryID =").substringBefore("metadataLoadIdentity.commandReturned(")
        assertTrue("an unreadable old entry cannot be evidence of a change",
            command.contains("previousEntryID != null || mpv.getPropertyInt(\"playlist-count\") == 0") &&
                command.contains("metadataEntryID == null && previousKnown") &&
                command.contains("it != previousEntryID"))
        val load = MpvMetadataLoadIdentity()
        load.begin(1)
        load.started(11)
        assertFalse(load.acceptsClock(1))
        load.commandReturned(1, 11)
        assertTrue(load.acceptsClock(1))
        load.begin(2)
        load.commandReturned(2, null, clockFallback = 12)
        load.started(11)
        assertFalse(load.acceptsClock(2))
        load.started(12)
        assertTrue(load.acceptsClock(2))
        load.loaded()
        assertEquals(null, load.capture(2, 12))
        load.queueOverflow()
        load.started(12)
        assertFalse(load.acceptsClock(2))
        load.retire()
        assertFalse(load.acceptsClock(2))
    }

    @Test fun `a viewer seek can land at the end without lending its authority to another seek or load`() {
        val guard = MpvKeptOpenPositionPolicy()
        guard.commandAccepted()
        assertTrue(guard.delivers(100.0, 100.0, settled = false))
        guard.observeSeek()
        assertTrue(guard.delivers(100.0, 100.0, settled = false))
        guard.observeRestart(settled = true)
        assertTrue(guard.delivers(100.0, 100.0, settled = true))
        guard.observeSeek()
        assertFalse(guard.delivers(100.0, 100.0, settled = true))
        guard.commandAccepted()
        guard.reset()
        guard.observeSeek()
        assertFalse(guard.delivers(100.0, 100.0, settled = false))
        guard.observeRestart(settled = true)
        assertTrue(guard.delivers(99.0, 100.0, settled = true))
    }
}

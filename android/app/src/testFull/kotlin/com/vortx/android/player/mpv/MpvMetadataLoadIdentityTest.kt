package com.vortx.android.player.mpv

import com.vortx.android.model.Playable
import com.vortx.android.player.EpisodeClosingFrames
import com.vortx.android.player.MpvEofDedupe
import com.vortx.android.player.MpvPrefetchCommandSink
import com.vortx.android.player.MpvPrefetchHandoff
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.PlayerProgressSnapshot
import com.vortx.android.player.PlayerProgressTimeline
import com.vortx.android.player.PlayerState
import com.vortx.android.player.isRejectedPlayerEnd
import com.vortx.android.skip.SkipTimeline
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** Calls the actual production correlation primitive. Authored, UNRUN; no native playback claim. */
class MpvMetadataLoadIdentityTest {
    @Test fun pendingSeekNeedsFinalBytesOnThatExactEntryAndRevisionAndCannotProvePlayback() {
        val input = MpvMetadataLoadIdentity().apply {
            begin(1); commandReturned(1, 41L); started(41L); loaded()
        }
        val facts = mapOf("file-size" to "32165106", "stream-pos" to "32165101",
            "file-format" to "matroska,webm", "duration" to "699.988560",
            "demuxer-cache-time" to "699.988560", "demuxer-cache-state" to """{"eof":true}""")
        fun measure(revision: Long = 2, sample: Map<String, String> = facts) =
            input.pendingSeekDuration(1L, revision, { 41L }, sample::get)
        assertNull(measure())
        input.seek(2L)
        assertNull(measure(3))
        assertNull(measure(sample = facts - "file-size"))
        assertNull(measure(sample = facts + ("file-format" to "hls")))
        assertNull(measure(sample = facts + ("stream-pos" to "16000000")))
        assertNull(measure(sample = facts + ("demuxer-cache-time" to "300")))
        assertNull(measure(sample = facts - "demuxer-cache-state"))
        assertEquals(699_988L, measure())
        assertFalse(input.readToEnd(1L, 2L))
        var entry = 41L
        assertNull(input.pendingSeekDuration(1L, 2L, { entry++ }, facts::get))
        input.settledSeek(1L, 2L)
        assertNull(measure())
    }

    @Test fun headerlessFinalPacketNeedsDemuxerEofAndMatchingClockOnThisInput() {
        fun proof(offset: Long, eof: Boolean, ahead: String = "699.988560", swap: Boolean = false): Boolean {
            val gate = MpvMetadataLoadIdentity().apply {
                begin(1); commandReturned(1, 41L); started(41L); loaded()
            }
            val facts = mapOf("file-size" to "32165106", "stream-pos" to offset.toString(),
                "file-format" to "mkv", "duration" to "699.988560", "time-pos" to "698.667000",
                "demuxer-cache-time" to ahead, "demuxer-cache-state" to """{"eof":$eof}""")
            var entry = 41L
            gate.observeFileEnd(1, { entry }) { key ->
                if (swap && key == "demuxer-cache-state") entry++
                facts[key]
            }
            gate.ended(eof = true)
            return gate.readToEnd(1, requireFinalPacket = true)
        }
        assertTrue(proof(32165101, true))
        assertFalse(proof(32165101, false))
        assertFalse(proof(32165101, true, "698.0"))
        assertFalse(proof(32165101, true, swap = true))
        assertFalse(proof(32132940, true))
    }

    @Test fun headerlessMkvNeedsTheFinalPacketOnTheSettledSeekBeforeItsDurationCanFinishTheEpisode() {
        val evidence = MpvDurationEvidence()
        val input = MpvMetadataLoadIdentity().apply {
            begin(1); commandReturned(1, 41L); started(41L); this.loaded()
        }
        fun sample(time: Long, offset: Long, revision: Long? = null): Long? {
            evidence.observe(time * 1000, time * 1000)
            input.observeFileEnd(1L, { 41L }) { key -> when (key) {
                "file-size" -> "700000000"
                "stream-pos" -> offset.toString()
                "file-format" -> "matroska,webm"
                "duration", "time-pos", "demuxer-cache-time" -> time.toString()
                "demuxer-cache-state" -> null
                else -> throw AssertionError(key)
            } }
            return evidence.confirmEnd(time * 1000, input.readToEnd(1L, revision, requireFinalPacket = true))
        }
        assertNull(sample(314L, 314000000L))
        assertNull(sample(699L, 699999999L))
        assertTrue(input.readToEnd(1L))
        assertFalse(input.readToEnd(1L, requireFinalPacket = true))
        assertNull(sample(700L, 700000000L, 2L))
        assertTrue(input.readToEnd(1L, requireFinalPacket = true))
        input.seek(3L)
        assertNull(sample(700L, 700000000L, 3L))
        input.settledSeek(1L, 3L)
        assertNull(sample(700L, 700000000L, 2L))
        val duration = requireNotNull(sample(700L, 700000000L, 3L))
        assertEquals(700_000L, duration)
        val end = PlayerState(positionMs = duration, durationMs = duration, seekLoad = 1L, seekRevision = 3L,
            seekLandingMs = duration, startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
        assertTrue(end.reachedMpvEnd(Playable("https://fixture.invalid/show.mkv", "Show")))
    }

    @Test fun onlyExactNativeFileBytesOnThisEntryCanSurviveACleanEnd() {
        fun loaded() = MpvMetadataLoadIdentity().apply {
            begin(1); commandReturned(1, 41L); started(41L); this.loaded()
        }
        fun probe(gate: MpvMetadataLoadIdentity, offset: String? = "5000000000", size: String? = "5000000000",
                  format: String = "matroska,webm", time: String? = "1699.5", readAhead: String? = "1699.5",
                  playing: () -> Long? = { 41L }) {
            gate.observeFileEnd(1L, playing) { key ->
                when (key) {
                    "file-size" -> size
                    "stream-pos" -> offset
                    "file-format" -> format
                    "time-pos" -> time
                    "demuxer-cache-time" -> readAhead
                    "duration" -> "1700"
                    "demuxer-cache-state" -> null
                    else -> throw AssertionError(key)
                }
            }
        }
        for (value in listOf(null, "0", "-1", "5000000000.0", "unknown")) {
            val gate = loaded()
            probe(gate, value)
            probe(gate, size = value)
            assertFalse(gate.readToEnd(1))
        }
        for (type in listOf("hls", "dash", "unknown", "")) {
            val gate = loaded(); probe(gate, format = type)
            assertFalse(gate.readToEnd(1))
        }
        val interrupted = loaded()
        probe(interrupted)
        interrupted.seek()
        probe(interrupted)
        interrupted.ended(eof = true)
        assertFalse(interrupted.readToEnd(1))
        val resumed = loaded()
        probe(resumed)
        resumed.seek(4L)
        assertFalse(resumed.readToEnd(1))
        resumed.settledSeek(2, 4)
        resumed.settledSeek(1, 3)
        probe(resumed)
        assertFalse(resumed.readToEnd(1, 4))
        resumed.settledSeek(1, 4)
        assertFalse(resumed.readToEnd(1, 4))
        probe(resumed)
        assertTrue(resumed.readToEnd(1, 4))
        assertFalse(resumed.readToEnd(1, 3))
        assertFalse(resumed.readToEnd(1))
        resumed.seek(5L)
        resumed.settledSeek(1, 4)
        probe(resumed)
        assertFalse(resumed.readToEnd(1, 5))
        resumed.settledSeek(1, 5)
        probe(resumed)
        resumed.ended(eof = true)
        assertTrue(resumed.readToEnd(1, 5))
        assertFalse(resumed.readToEnd(2, 5))
        val replaced = loaded()
        var entry = 41L
        probe(replaced) { entry++ }
        assertFalse(replaced.readToEnd(1))
        val ended = loaded()
        probe(ended)
        assertTrue(ended.readToEnd(1))
        assertFalse(ended.readToEnd(2))
        ended.ended(eof = true)
        assertTrue(ended.readToEnd(1))
        ended.begin(2)
        assertFalse(ended.readToEnd(1))
        assertFalse(ended.readToEnd(2))
        for (stop in listOf<(MpvMetadataLoadIdentity) -> Unit>({ it.ended() }, { it.started(42) },
            { it.retire() }, { it.seek() }, { it.queueOverflow() }, { it.redirected(41, 42, 1) })) {
            val gate = loaded(); probe(gate); stop(gate)
            assertFalse(gate.readToEnd(1))
        }
    }

    @Test fun acceptsSmallTailAndMkvOnlyWhenReadAheadStaysAtPicture() {
        fun loaded() = MpvMetadataLoadIdentity().apply {
            begin(1); commandReturned(1, 41L); started(41L); this.loaded()
        }
        fun probe(gate: MpvMetadataLoadIdentity, offset: String, size: String,
                  format: String = "mkv", time: String? = "1699.5", readAhead: String? = "1699.5") {
            gate.observeFileEnd(1L, { 41L }) { key -> when (key) {
                "file-size" -> size
                "stream-pos" -> offset
                "file-format" -> format
                "time-pos" -> time
                "demuxer-cache-time" -> readAhead
                "duration" -> "1700"
                "demuxer-cache-state" -> null
                else -> error(key)
            } }
        }
        val mkv = loaded(); probe(mkv, "30711572", "30712569"); assertTrue(mkv.readToEnd(1)); mkv.ended(eof = true); assertTrue(mkv.readToEnd(1))
        val longFast = loaded(); probe(longFast, "30740631", "30740638", "mp4"); assertTrue(longFast.readToEnd(1))
        val exactBoundary = loaded(); probe(exactBoundary, "999000", "1000000", "mp4"); assertTrue(exactBoundary.readToEnd(1))
        val tooManyBytes = loaded(); probe(tooManyBytes, "30471271", "30740654", "mp4"); assertFalse(tooManyBytes.readToEnd(1))
        val oneTooMany = loaded(); probe(oneTooMany, "998999", "1000000", "mp4"); assertFalse(oneTooMany.readToEnd(1))
        val twoSeconds = loaded(); probe(twoSeconds, "999000", "1000000", time = "1697.5"); assertTrue(twoSeconds.readToEnd(1))
        val late = loaded(); probe(late, "999000", "1000000", time = "1697.499"); assertFalse(late.readToEnd(1))
        val missingTime = loaded(); probe(missingTime, "999000", "1000000", time = null); assertFalse(missingTime.readToEnd(1))
        val malformed = loaded(); probe(malformed, "999000", "1000000", format = "mkv,webm"); assertTrue(malformed.readToEnd(1))
        val negativePosition = loaded(); probe(negativePosition, "-1", "1000000"); assertFalse(negativePosition.readToEnd(1))
    }

    @Test fun aTrailingMp4IndexNeedsBothMediaEofAndTheDeclaredEndEvenAfterASeek() {
        fun proof(format: String = "mov,mp4,m4a", offset: String = "30471271", duration: String? = "700",
                  time: String = "698.5", buffered: String = "699.8", cache: String? = """{"eof":true}""",
                  revision: Long? = null): Boolean {
            val gate = MpvMetadataLoadIdentity().apply {
                begin(1); commandReturned(1, 41L); started(41L); loaded()
                if (revision != null) { seek(revision); settledSeek(1, revision) }
            }
            val facts = mapOf("file-size" to "30740654", "stream-pos" to offset, "file-format" to format,
                "time-pos" to time, "demuxer-cache-time" to buffered, "duration" to duration,
                "demuxer-cache-state" to cache)
            gate.observeFileEnd(1, { 41L }, facts::get)
            gate.ended(eof = true)
            return gate.readToEnd(1, revision)
        }
        for (revision in listOf(null, 4L, 5L)) {
            assertTrue(proof(revision = revision))
            assertTrue(proof(format = "mp4", revision = revision))
            assertFalse(proof(cache = null, revision = revision))
            assertFalse(proof(cache = """{"eof-cached":true,"eof":false}""", revision = revision))
            assertFalse(proof(offset = "1234", revision = revision))
            assertFalse(proof(format = "matroska", revision = revision))
            assertFalse(proof(buffered = "698.5", revision = revision))
            for (format in listOf("matroska", "mp4")) {
                assertFalse(proof(format, "30740654", time = "688.5", buffered = "689", revision = revision))
                assertFalse(proof(format, "30740654", time = "696.9", buffered = "698.8", revision = revision))
                assertTrue(proof(format, "30740654", time = "697", buffered = "699", revision = revision))
                for (bad in listOf(null, "unknown", "NaN", "Infinity", "0"))
                    assertFalse(proof(format, "30740654", duration = bad, revision = revision))
            }
        }
    }

    // Real property shapes from 700 s of selected picture/sound and a 711 s embedded subtitle.
    private val matroskaTracks = """[
        {"type":"video","selected":true,"external":false,"metadata":{"DURATION":"00:11:40.000000000"}},
        {"type":"audio","selected":true,"external":false,"metadata":{"DURATION":"00:11:40.032000000"}},
        {"type":"sub","selected":false,"external":false,"metadata":{"DURATION":"00:11:51.000000000"}}
    ]"""
    private val mp4Tracks = """[
        {"type":"video","selected":true,"external":false,"demux-duration":700},
        {"type":"audio","selected":true,"external":false,"demux-duration":700.032},
        {"type":"sub","selected":true,"external":false,"demux-duration":711}
    ]"""

    private fun handoff(mp4: Boolean, tracks: String? = if (mp4) mp4Tracks else matroskaTracks,
                        lastMs: Long = 699_900L, startMs: Long? = null, cachedEof: Boolean = true,
                        terminal: MpvTerminalReason = MpvTerminalReason.EOF, prepared: Boolean = true,
                        headerMs: Long = 711_000L): Boolean {
        val input = MpvMetadataLoadIdentity().apply {
            begin(1); commandReturned(1, 41L); started(41L); loaded()
        }
        val file = Playable("https://fixture.invalid/one", "Episode", mountIdentity = Any())
        val prefetch = MpvPrefetchHandoff<Long>(64L * 1024 * 1024)
        if (prepared) {
            val commands = object : MpvPrefetchCommandSink {
                override fun setPrefetchOption(name: String, value: String) = true
                override fun appendPrefetchEntry(url: String) = 42L
                override fun removePrefetchEntry(id: Long) = true
            }
            prefetch.arm(1, "https://fixture.invalid/two", true, false, commands)
            assertTrue(prefetch.keepsOpen(1))
        }
        val closing = EpisodeClosingFrames()
        var live = PlayerState(positionMs = startMs ?: lastMs - 800, durationMs = headerMs,
            startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK, seekLoad = 2, seekRevision = 2)
        closing.observe(live, false, 0)
        if (startMs != null) {
            input.seek(3)
            live = live.copy(seekRevision = 3, seekPending = true, seekTargetMs = 696_000L)
            closing.observe(live, false, 100)
            input.settledSeek(1, 3)
            live = live.copy(seekPending = false, seekTargetMs = null, seekLandingMs = 696_000L)
        }
        live = live.copy(positionMs = lastMs - 500)
        closing.observe(live, false, 1000)
        val facts = mapOf("file-size" to if (mp4) "22714058" else "22602978",
            "stream-pos" to if (mp4) "22523047" else "22597897",
            "file-format" to if (mp4) "mov,mp4,m4a,3gp,3g2,mj2" else "mkv",
            "time-pos" to (live.positionMs / 1000.0).toString(), "duration" to (headerMs / 1000.0).toString(),
            "demuxer-cache-time" to (lastMs / 1000.0).toString(), "track-list" to tracks,
            "demuxer-cache-state" to """{"eof":$cachedEof}""")
        input.observeFileEnd(1, { 41L }, facts::get)
        live = live.copy(positionMs = lastMs - 100)
        closing.observe(live, false, 1400)
        val writes = mutableListOf<PlayerProgressSnapshot>()
        val history = PlayerProgressTimeline("one", PlaybackOwnerToken(), { true }, { _, _ -> true },
            { writes += it }, mountedState = { live })
        history.local(live.positionMs, live.durationMs)
        val event = MpvTerminalEvent(terminal)
        val result = MpvTerminalState().onTerminal(event)
        if (prepared && result.hasEnded) {
            val once = MpvEofDedupe<Long>()
            assertTrue(once.keptOpenEnd(true, prefetch.armed?.owner, 1))
            assertFalse(once.keptOpenEnd(true, prefetch.armed?.owner, 1))
        } else input.ended(eof = result.hasEnded)
        live = live.copy(positionMs = lastMs, hasEnded = result.hasEnded, hasError = result.hasError, isPaused = true)
        closing.observe(live, false, 1500)
        val advance = history.admitsEnd(live) && closing.canHandoff(live, file, SkipTimeline(emptyList(), 0.0),
            waiting = false, autoplay = true, nowMs = 1500) {
            input.readToEnd(1, live.seekRevision.takeUnless { it == live.seekLoad })
        }
        if (result.hasEnded) {
            assertTrue(live.isRejectedPlayerEnd(file))
            history.exit(live, file, viewerExit = true)
            assertEquals(0.0, history.scrobbleStopProgress(false)!!, 0.0)
            if (lastMs > headerMs * 95 / 100) assertTrue(writes.all { it.historyDurationMs == 0L })
        }
        return advance
    }

    @Test fun longerEmbeddedTrackAllowsNextWithOrWithoutPrefetchAndAfterEitherSeekDirection() {
        for (mp4 in listOf(false, true)) for (prepared in listOf(false, true))
            for (start in listOf(null, 40_000L, 699_600L))
                assertTrue("mp4=$mp4 prepared=$prepared start=$start", handoff(mp4, startMs = start, prepared = prepared))
    }

    private fun selectedPair(mp4: Boolean): JSONArray {
        val tracks = JSONArray(if (mp4) mp4Tracks else matroskaTracks)
        return JSONArray().put(tracks.getJSONObject(0)).put(tracks.getJSONObject(1))
    }

    @Test fun matchingPictureAndSoundReachTheEndWithoutAHeaderLengthSubtitle() {
        for (mp4 in listOf(false, true)) {
            val late = if (mp4) mp4Tracks.replace("711", "706")
                else matroskaTracks.replace("00:11:51", "00:11:46")
            val unmarked = selectedPair(mp4).put(JSONObject().put("type", "sub")
                .put("external", false).put("selected", false)).toString()
            for (tracks in listOf(late, unmarked, selectedPair(mp4).toString()))
                for (prepared in listOf(false, true)) for (start in listOf(null, 40_000L, 699_600L))
                    assertTrue("mp4=$mp4 prepared=$prepared start=$start", handoff(mp4, tracks,
                        startMs = start, prepared = prepared))
        }
        // Neither an unreadable caption length nor an external subtitle provides the proof.
        val malformed = matroskaTracks.replace("00:11:51.000000000", "00:61:51.000000000")
        val external = JSONArray(mp4Tracks).apply { getJSONObject(2).put("external", true) }.toString()
        for ((mp4, tracks) in listOf(false to malformed, true to external)) {
            assertTrue(handoff(mp4, tracks))
            val noSound = JSONArray(tracks).apply { getJSONObject(1).put("selected", false) }
            assertFalse(handoff(mp4, noSound.toString()))
        }
    }

    @Test fun withoutAnExplanationBothSelectedInternalTracksMustFinishAtTheReadCursor() {
        for (mp4 in listOf(false, true)) {
            val pair = selectedPair(mp4).toString()
            assertFalse(handoff(mp4, pair, cachedEof = false))
            assertFalse(handoff(mp4, pair, lastMs = 697_500L))
            for (index in 0..1) {
                fun altered(key: String, value: Any) = selectedPair(mp4).apply {
                    getJSONObject(index).put(key, value)
                }.toString()
                assertFalse(handoff(mp4, altered("selected", false)))
                assertFalse(handoff(mp4, altered("external", true)))
                assertFalse(handoff(mp4, altered("demux-duration", 0)))
                assertFalse(handoff(mp4, altered("demux-duration", 711)))
                assertFalse(handoff(mp4, altered("demux-duration", 698.95)))
                val missing = selectedPair(mp4).apply {
                    getJSONObject(index).remove(if (mp4) "demux-duration" else "metadata")
                }
                assertFalse(handoff(mp4, missing.toString()))
                val single = JSONArray().put(selectedPair(mp4).getJSONObject(index))
                assertFalse(handoff(mp4, single.toString()))
                val duplicate = selectedPair(mp4).put(selectedPair(mp4).getJSONObject(index))
                assertFalse(handoff(mp4, duplicate.toString()))
            }
        }
        // Two close lengths can still contradict the demux cursor on the earlier track.
        val early = selectedPair(true).apply {
            getJSONObject(0).put("demux-duration", 698.8)
            getJSONObject(1).put("demux-duration", 699.7)
        }
        assertFalse(handoff(true, early.toString()))
        val malformed = selectedPair(false).toString().replace("00:11:40.000000000", "00:61:40.000000000")
        assertFalse(handoff(false, malformed))
    }

    @Test fun truncationOrAnAbortedLoadCannotBecomeAnExplainedEndOrAWatch() {
        for (mp4 in listOf(false, true)) {
            assertFalse(handoff(mp4, lastMs = 530_000L))
            assertFalse(handoff(mp4, lastMs = 689_000L, headerMs = 700_000L))
            assertFalse(handoff(mp4, lastMs = 697_500L))
            assertFalse(handoff(mp4, cachedEof = false))
            assertFalse(handoff(mp4, tracks = null))
            for (reason in listOf(MpvTerminalReason.STOP, MpvTerminalReason.ERROR, MpvTerminalReason.QUIT))
                assertFalse(handoff(mp4, terminal = reason))
        }
        assertFalse(handoff(false, matroskaTracks.replace("00:11:40.000000000", "00:11:51.000000000")))
        assertFalse(handoff(true, mp4Tracks.replace("700.032", "711")))
        assertFalse(handoff(true, mp4Tracks.replace("711", "710.9"), lastMs = 689_000L))
    }

    @Test fun nativeSeekStillPermanentlyDisqualifiesTheTailWitness() {
        val gate = MpvMetadataLoadIdentity().apply {
            begin(1); commandReturned(1, 41L); started(41L); this.loaded()
        }
        gate.observeFileEnd(1L, { 41L }) { key -> when (key) {
            "file-size" -> "1000000"
            "stream-pos" -> "999000"
            "file-format" -> "mkv"
            "time-pos" -> "1699.5"
            "demuxer-cache-time" -> "1699.5"
            "duration" -> "1700"
            "demuxer-cache-state" -> null
            else -> error(key)
        } }
        gate.seek()
        assertFalse(gate.readToEnd(1))
    }

    @Test fun startAndLoadedBeforeReturnStillAdmitExactLongID() {
        val gate = MpvMetadataLoadIdentity()
        val id = Int.MAX_VALUE.toLong() + 100L
        gate.begin(1); gate.started(id); gate.loaded()
        assertNull(gate.capture(1, id))
        gate.commandReturned(1, id)
        assertEquals(id, gate.capture(1, id)?.entryID)
    }

    @Test fun returnBeforeEventsNeedsBothOriginalEvents() {
        val gate = MpvMetadataLoadIdentity()
        gate.begin(1); gate.commandReturned(1, 42)
        assertNull(gate.capture(1, 42))
        gate.started(42); assertNull(gate.capture(1, 42))
        gate.loaded(); assertNotNull(gate.capture(1, 42))
    }

    @Test fun lateOldEventsAndReturnCannotRebindSameURLReload() {
        val gate = MpvMetadataLoadIdentity()
        gate.begin(1); gate.commandReturned(1, 10); gate.started(10); gate.loaded()
        val old = requireNotNull(gate.capture(1, 10))
        gate.begin(2); gate.commandReturned(2, 11)
        gate.started(10); gate.loaded(); gate.commandReturned(1, 10)
        assertNull(gate.capture(2, 11)); assertFalse(gate.accepts(old, 2, 10))
        gate.started(11); gate.loaded(); assertNotNull(gate.capture(2, 11))
        gate.begin(3); gate.commandReturned(3, 12)
        assertNull(gate.capture(3, 10)) // Same URL A again is a different native ID, not A's old receipt.
    }

    @Test fun nativePlayingEntryChangeInvalidatesSuspendedSample() {
        val gate = MpvMetadataLoadIdentity()
        gate.begin(7); gate.commandReturned(7, 71); gate.started(71); gate.loaded()
        val read = requireNotNull(gate.capture(7, 71))
        assertFalse(gate.accepts(read, 7, 72))
        gate.started(72); gate.loaded()
        assertFalse(gate.accepts(read, 7, 71))
    }

    @Test fun missingMalformedFailedAndEndedIdentityNeverProduceFacts() {
        val gate = MpvMetadataLoadIdentity()
        gate.begin(1); gate.commandReturned(1, null); gate.started(10); gate.loaded()
        assertNull(gate.capture(1, 10))
        gate.commandReturned(1, -1); assertNull(gate.capture(1, -1))
        gate.commandReturned(1, 10); gate.started(-1); gate.loaded()
        assertNull(gate.capture(1, 10))
        gate.started(10); gate.loaded(); gate.ended(); assertNull(gate.capture(1, 10))
    }

    @Test fun lostEventOrderAndReleaseFailClosedUntilNewLoad() {
        val gate = MpvMetadataLoadIdentity()
        gate.begin(1); gate.commandReturned(1, 10); gate.started(10); gate.loaded()
        gate.queueOverflow(); gate.started(10); gate.loaded(); assertNull(gate.capture(1, 10))
        gate.begin(2); gate.commandReturned(2, 20); gate.started(20); gate.loaded()
        assertNotNull(gate.capture(2, 20))
        gate.retire(); gate.started(20); gate.loaded(); gate.commandReturned(2, 20)
        assertNull(gate.capture(2, 20))
    }
}

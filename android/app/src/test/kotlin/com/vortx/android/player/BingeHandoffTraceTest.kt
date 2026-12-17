package com.vortx.android.player

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The release lines that time a binge handoff (Apple `BingeHandoffTraceTests`). */
class BingeHandoffTraceTest {
    private val remote = "https://user:pass@cdn.example.test:8443/dl/secret-token/file.mkv?apikey=abc"

    @Test fun `a load is an add-on, final or loopback load`() {
        assertEquals(PlayerLoadTransportKind.ADDON, PlayerLoadTransportKind.classify(remote))
        assertEquals(PlayerLoadTransportKind.FINAL, PlayerLoadTransportKind.classify(remote, resolvedFinal = true))
        for (url in listOf("http://127.0.0.1:11470/hash/0", "http://localhost:8080/x", "http://[::1]:9000/y",
            "http://127.8.0.2/z", "http://media.localhost/w")) {
            assertEquals(url, PlayerLoadTransportKind.LOOPBACK, PlayerLoadTransportKind.classify(url))
            assertEquals(url, PlayerLoadTransportKind.LOOPBACK, PlayerLoadTransportKind.classify(url, resolvedFinal = true))
        }
    }

    @Test fun `the issued line names the host and a short hash, never the path, query or credentials`() {
        val line = PlayerLoadDiagnostics.issuedLine(4L, 7L, PlayerLoadTransportKind.ADDON, remote, 12_500L)
        assertTrue(line, line.startsWith("loadfile issued token=4 entry=7 kind=addon host=cdn.example.test url=<url:"))
        assertTrue(line, line.endsWith(" start=12.500"))
        for (secret in listOf("secret", "apikey", "pass", "/dl/", "8443")) assertFalse(secret, line.contains(secret))
        val fromTop = PlayerLoadDiagnostics.issuedLine(5L, null, PlayerLoadTransportKind.LOOPBACK, "http://127.0.0.1:11470/h/0", 0L)
        assertTrue(fromTop, fromTop.contains("entry=- kind=loopback host=127.0.0.1 ") && fromTop.endsWith(" start=-"))
        val unparsable = PlayerLoadDiagnostics.issuedLine(6L, 1L, PlayerLoadTransportKind.ADDON, "not a url with spaces", 0L)
        assertTrue(unparsable, unparsable.contains(" host=- "))
    }

    @Test fun `start-file and open stats print dashes for what is unknown`() {
        assertEquals("start-file token=4 entry=7 afterLoadfileMs=12", PlayerLoadDiagnostics.startFileLine(4L, 7L, 12L))
        assertEquals("start-file token=- entry=9 afterLoadfileMs=-", PlayerLoadDiagnostics.startFileLine(null, 9L, null))
        assertEquals("open stats token=4 format=matroska,webm openMs=6700 byteSeeks=3",
            PlayerLoadDiagnostics.openStatsLine(4L, "matroska,webm", 6_700L, 3L))
        assertEquals("open stats token=4 format=- openMs=- byteSeeks=-", PlayerLoadDiagnostics.openStatsLine(4L, null, null, null))
        assertEquals("mov,mp4xtoken1", PlayerLoadDiagnostics.sanitizedFormat("mov,mp4 /x?token=1\n"))
        assertEquals(32, PlayerLoadDiagnostics.sanitizedFormat("a".repeat(80)).length)
    }

    @Test fun `the byte-level seek count is read from the demuxer cache state`() {
        assertEquals(3L, PlayerLoadDiagnostics.byteLevelSeeks("{\"fw-bytes\":1024,\"debug-byte-level-seeks\":3,\"idle\":true}"))
        assertEquals(0L, PlayerLoadDiagnostics.byteLevelSeeks("{\"debug-byte-level-seeks\": 0}"))
        assertNull(PlayerLoadDiagnostics.byteLevelSeeks("{\"debug-low-level-seeks\":4}"))
        assertNull(PlayerLoadDiagnostics.byteLevelSeeks(null))
        assertNull(PlayerLoadDiagnostics.byteLevelSeeks("{\"debug-byte-level-seeks\":-1}"))
    }

    @Test fun `the ledger times one load from loadfile even when START_FILE beats the command return`() {
        var now = 1_000L
        val ledger = PlayerLoadTimingLedger { now }
        ledger.begin(4L, remote, 0L)
        now = 1_010L
        val early = requireNotNull(ledger.startFile(7L, 4L))
        assertEquals("start-file token=4 entry=7 afterLoadfileMs=10", early.line)
        assertEquals(remote, early.owner?.url)
        now = 1_020L
        assertTrue(requireNotNull(ledger.issued(7L)).startsWith("loadfile issued token=4 entry=7 kind=addon "))
        now = 7_700L
        val opened = ledger.currentOwner(4L)
        val line = opened?.openStats("matroska,webm", "{\"debug-byte-level-seeks\":2}")
        assertEquals("open stats token=4 format=matroska,webm openMs=6700 byteSeeks=2", line)
        assertEquals(remote, opened?.url)
        assertEquals(remote, ledger.currentOwner(4L)?.url)
        val stale = requireNotNull(ledger.startFile(3L, 4L))
        assertEquals("start-file token=- entry=3 afterLoadfileMs=-", stale.line)
        assertNull(stale.owner)
        assertNull(PlayerLoadTimingLedger { 0L }.currentOwner(4L))
        assertNull("a cleared ledger (a trailer load) narrates nothing", PlayerLoadTimingLedger { 0L }.startFile(1L, 4L))
        ledger.clear()
        assertNull(ledger.startFile(7L, 4L))
        assertNull(ledger.currentOwner(4L))
    }

    @Test fun `missing command results accept only a proven clock fallback after return`() {
        val ledger = PlayerLoadTimingLedger { 0L }
        ledger.begin(1L, "same", 0L, mount = Any())
        ledger.issued(21L)
        assertEquals("same", ledger.startFile(21L, 1L)?.owner?.url)
        val second = Any()
        ledger.begin(2L, "same", 0L, mount = second)
        ledger.issued(null, clockFallback = 22L)
        assertNull(ledger.startFile(21L, 2L)?.owner)
        assertTrue(ledger.startFile(22L, 2L)?.owner?.mount === second)
        ledger.begin(3L, "same", 0L, mount = Any())
        ledger.issued(null)
        assertNull(ledger.startFile(22L, 3L)?.owner)
        assertNull(ledger.startFile(-1L, 3L)?.owner)
    }

    @Test fun `one summary from the end of an episode to the next one's first frame and audio`() {
        var now = 1_000L
        val lines = mutableListOf<String>()
        val recorder = BingeHandoffRecorder<String>(nowMs = { now }, label = { it }, emit = { lines += it })
        recorder.armAtEof()
        now = 1_200L; recorder.mark(BingeHandoffMark.LOADFILE, "next")
        now = 1_250L; recorder.mark(BingeHandoffMark.START_FILE, "next")
        now = 1_260L; recorder.mark(BingeHandoffMark.LOADED, "trailer")
        now = 1_300L; recorder.bind("next")
        now = 7_900L; recorder.mark(BingeHandoffMark.LOADED, "next")
        now = 8_000L; recorder.mark(BingeHandoffMark.LOADED, "next")
        now = 8_100L; recorder.mark(BingeHandoffMark.FRAME, "next")
        assertTrue(lines.isEmpty())
        now = 8_400L; recorder.mark(BingeHandoffMark.AUDIO, "next")
        assertEquals(listOf("handoff token=next eof=+0ms loadfile=+200ms start=+250ms loaded=+6900ms frame=+7100ms " +
            "audio=+7400ms prefetch=not-armed transport=addon"), lines)
        now = 9_000L; recorder.mark(BingeHandoffMark.AUDIO, "next"); recorder.finish("next")
        assertEquals(1, lines.size)
    }

    @Test fun `a lane without audio writes a partial line and a retry rebinds`() {
        var now = 10_000L
        val lines = mutableListOf<String>()
        val recorder = BingeHandoffRecorder<String>(nowMs = { now }, label = { it }, emit = { lines += it })
        recorder.armAtEof()
        now = 10_500L; recorder.bind("exo")
        now = 12_000L; recorder.mark(BingeHandoffMark.FRAME, "exo")
        recorder.finish("other")
        assertTrue(lines.isEmpty())
        recorder.finish("exo")
        assertEquals(listOf("handoff token=exo eof=+0ms loadfile=+500ms start=- loaded=- frame=+2000ms audio=- " +
            "prefetch=not-armed transport=addon"), lines)

        lines.clear()
        now = 20_000L; recorder.armAtEof()
        now = 20_100L; recorder.mark(BingeHandoffMark.LOADFILE, "first"); recorder.bind("first")
        now = 20_200L; recorder.mark(BingeHandoffMark.START_FILE, "first")
        now = 23_000L; recorder.mark(BingeHandoffMark.LOADFILE, "second"); recorder.bind("second")
        now = 24_000L; recorder.mark(BingeHandoffMark.FRAME, "first")
        now = 24_500L; recorder.mark(BingeHandoffMark.FRAME, "second")
        now = 24_600L; recorder.mark(BingeHandoffMark.AUDIO, "second")
        assertEquals(listOf("handoff token=second eof=+0ms loadfile=+3000ms start=- loaded=- frame=+4500ms " +
            "audio=+4600ms prefetch=not-armed transport=addon"), lines)
    }

    @Test fun `an engine loadfile after the bind replaces the bind time once`() {
        // Android builds the next engine after the accepted switch, so the bind comes first.
        var now = 50_000L
        val lines = mutableListOf<String>()
        val recorder = BingeHandoffRecorder<String>(nowMs = { now }, label = { it }, emit = { lines += it })
        recorder.armAtEof()
        now = 50_100L; recorder.bind("next")
        now = 50_400L; recorder.mark(BingeHandoffMark.LOADFILE, "next")
        now = 50_500L; recorder.mark(BingeHandoffMark.START_FILE, "next")
        now = 50_600L; recorder.mark(BingeHandoffMark.LOADFILE, "next")
        now = 51_000L; recorder.mark(BingeHandoffMark.FRAME, "next")
        now = 51_200L; recorder.mark(BingeHandoffMark.AUDIO, "next")
        assertEquals(listOf("handoff token=next eof=+0ms loadfile=+400ms start=+500ms loaded=- frame=+1000ms " +
            "audio=+1200ms prefetch=not-armed transport=addon"), lines)
    }

    @Test fun `nothing is written without a fresh end of episode`() {
        var now = 30_000L
        val lines = mutableListOf<String>()
        val recorder = BingeHandoffRecorder<String>(nowMs = { now }, label = { it }, emit = { lines += it })
        recorder.bind("manual")
        recorder.mark(BingeHandoffMark.FRAME, "manual"); recorder.mark(BingeHandoffMark.AUDIO, "manual")
        recorder.finish("manual")
        now = 40_000L; recorder.armAtEof()
        now = 40_000L + BingeHandoffRecorder.MAX_ARM_AGE_MS + 1; recorder.bind("late")
        recorder.mark(BingeHandoffMark.FRAME, "late"); recorder.mark(BingeHandoffMark.AUDIO, "late")
        recorder.finish("late")
        assertTrue(lines.toString(), lines.isEmpty())
    }

    @Test fun `a new episode cannot adopt a previous load or audio mark from before EOF on a repeated URL`() {
        var now = 1_000L
        val lines = mutableListOf<String>()
        val recorder = BingeHandoffRecorder<String>(nowMs = { now }, label = { it }, emit = lines::add)
        recorder.mark(BingeHandoffMark.LOADFILE, "same")
        recorder.mark(BingeHandoffMark.AUDIO, "same")
        now = 2_000L
        recorder.armAtEof()
        now = 2_100L
        recorder.bind("same")
        now = 2_200L
        recorder.mark(BingeHandoffMark.FRAME, "same")
        assertTrue("A previous load supplied the new episode's audio: $lines", lines.isEmpty())
        recorder.finish("same")
        assertTrue(lines.single().contains("loadfile=+100ms"))
        assertTrue(lines.single().contains("frame=+200ms audio=-"))
    }

    @Test fun `only the current mount can time or finish the next episode on a repeated URL`() {
        var now = 0L
        val lines = mutableListOf<String>()
        val recorder = BingeHandoffRecorder<String>(nowMs = { now }, label = { it }, emit = lines::add)
        val old = Any()
        val current = Any()
        recorder.armAtEof()
        recorder.bind("same", mount = old)
        now = 100L
        recorder.bind("same", mount = current)
        now = 150L
        recorder.mark(BingeHandoffMark.FRAME, "same", old)
        recorder.finish("same", old)
        assertTrue(lines.isEmpty())
        now = 200L
        recorder.mark(BingeHandoffMark.FRAME, "same", current)
        recorder.finish("same", current)
        assertTrue(lines.single().contains("frame=+200ms"))
    }

    @Test fun `timing and prefetch follow the immutable event owner when a new file interrupts a native read`() {
        var now = 0L
        val ledger = PlayerLoadTimingLedger { now }
        val old = Any()
        val current = Any()
        ledger.begin(4L, remote, 0L, mount = old)
        val first = requireNotNull(ledger.startFile(7L, 4L)?.owner)
        now = 100L
        val late = requireNotNull(ledger.currentOwner(4L))
        now = 200L
        ledger.begin(5L, remote, 0L, mount = current)
        assertTrue(first.mount === old && late.mount === old)
        assertTrue(late.openStats(null, null).contains("token=4 format=- openMs=100"))
        assertNull(ledger.currentOwner(4L))
        assertNull(ledger.startFile(7L, 4L))
        assertTrue(ledger.currentOwner(5L)?.mount === current)
        val lines = mutableListOf<String>()
        val recorder = BingeHandoffRecorder<String>({ now }, { "next" }, lines::add)
        recorder.armAtEof()
        recorder.bind(remote, mount = old)
        recorder.notePrefetch(BingeHandoffPrefetch.USED, remote, old)
        recorder.bind(remote, mount = current)
        recorder.notePrefetch(BingeHandoffPrefetch.MISSED, late.url, late.mount)
        recorder.finish(remote, current)
        assertTrue(lines.single().contains("prefetch=not-armed"))
        recorder.armAtEof()
        recorder.mark(BingeHandoffMark.LOADFILE, remote, current)
        recorder.notePrefetch(BingeHandoffPrefetch.USED, remote, current)
        recorder.notePrefetch(BingeHandoffPrefetch.MISSED, late.url, late.mount)
        recorder.bind(remote, mount = current)
        recorder.finish(remote, current)
        assertTrue(lines.last().contains("prefetch=used"))
    }

    @Test fun `late engine marks from an earlier mount of the same URL cannot finish a retry`() {
        var now = 0L
        val lines = mutableListOf<String>()
        val recorder = BingeHandoffRecorder<String>({ now }, { it }, lines::add)
        val old = Any()
        val current = Any()
        recorder.armAtEof()
        recorder.bind("same", mount = old)
        now = 100L
        recorder.bind("same", mount = current)
        now = 150L
        for (mark in BingeHandoffMark.entries) recorder.mark(mark, "same", old)
        now = 200L
        recorder.mark(BingeHandoffMark.FRAME, "same", current)
        assertTrue(lines.toString(), lines.isEmpty())
        now = 250L
        recorder.mark(BingeHandoffMark.AUDIO, "same", current)
        assertTrue(lines.single(), lines.single().contains("loadfile=+100ms start=- loaded=- frame=+200ms audio=+250ms"))
    }

    @Test fun `a staged old mount cannot donate its audio to an episode with a reused URL`() {
        var now = 0L
        val lines = mutableListOf<String>()
        val recorder = BingeHandoffRecorder<String>({ now }, { it }, lines::add)
        val old = Any()
        val current = Any()
        recorder.armAtEof()
        recorder.mark(BingeHandoffMark.LOADFILE, "same", old)
        recorder.mark(BingeHandoffMark.AUDIO, "same", old)
        recorder.notePrefetch(BingeHandoffPrefetch.USED, "same", old)
        now = 200L
        recorder.bind("same", mount = current)
        recorder.mark(BingeHandoffMark.CLOCK, "same", current)
        assertTrue(lines.toString(), lines.isEmpty())
        recorder.finish("same", current)
        assertTrue(lines.single().contains("loadfile=+200ms start=- loaded=- frame=- audio=- clock=+200ms prefetch=not-armed"))
    }

    @Test fun `audio-only clocks and sidecar remounts never masquerade as rendered video`() {
        for (evidence in PlaybackStartupEvidence.entries) {
            val mark = evidence.handoffMark()
            when (evidence) {
                PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME -> assertEquals(BingeHandoffMark.FRAME, mark)
                PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK, PlaybackStartupEvidence.AUDIO_ONLY -> {
                    val lines = mutableListOf<String>()
                    val recorder = BingeHandoffRecorder<String>({ 10L }, { it }, lines::add)
                    recorder.armAtEof()
                    recorder.bind("next")
                    recorder.mark(requireNotNull(mark), "next")
                    recorder.finish("next")
                    val field = if (evidence == PlaybackStartupEvidence.AUDIO_ONLY) "audioOnly" else "clock"
                    assertTrue(lines.single().contains("frame=- audio=- $field=+0ms"))
                }
                else -> assertNull(mark)
            }
        }
    }
}

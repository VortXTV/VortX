package com.vortx.android.iptv

import java.nio.file.Files
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class LiveRecordRunTest {
    private val now = 1_800_000_000_000L
    private val programme = LiveGuideProgramme("a", "News", now, now + 90_000, null,
        LiveGuideOccurrence(recordStation, recordEvent))
    private val seed = LiveRecordPlaylist.parse(recordRoot, recordList())!!.entries.last()

    private class Input : LiveRecordInput {
        var tick = 0
        var closed = false
        val requests = mutableListOf<String>()
        var override: ((String) -> ByteArray?)? = null
        override fun read(url: String, playlist: Boolean): ByteArray {
            check(!closed)
            requests += url
            return override?.invoke(url) ?: if (playlist) recordList(51 + tick).replace("6.000", "5.125").toByteArray()
                else recordPackets()
        }
        override fun close() { closed = true }
    }

    @Test fun oneReaderPollsThroughPauseManualSavingAndReturnThenCloses() = runBlocking {
        val root = Files.createTempDirectory("record-reader").toFile()
        try {
            val library = LiveRecordStore(root, recordOwner, setOf(recordStation)) { true }
            val feed = Input()
            var mounts = 0
            val session = LiveRecordRun(recordRoot, recordStation, 6, seed, library, listOf(programme), feed,
                clock = { now + 5000L * feed.tick }, current = { true })
            session.run(approved = true, ready = { mounts++ }, pause = {
                feed.tick++
                when (feed.tick) {
                    1 -> { session.save(true); assertEquals(5125L, session.status.value.bufferMs) }
                    3 -> session.save(false)
                    5 -> session.stop()
                }
            })
            assertEquals(1, mounts)
            assertEquals((52..56).map { "$it.ts" }, feed.requests.filterNot { it == recordRoot }.map { it.substringAfterLast('/') })
            assertEquals(10_250L, library.saved(now + 40_000).single().durationMs)
            assertTrue(feed.closed)
            assertTrue(root.walk().none { it.name.startsWith("pending-") })
        } finally { root.deleteRecursively() }
    }

    @Test fun approvalOwnerAndRightsRemainRequiredBeforeEveryWrite() = runBlocking {
        for (failure in listOf("permission", "retired", "media", "encrypted", "sequence", "stale", "end")) {
            val root = Files.createTempDirectory("record-refusal").toFile()
            try {
                var active = true
                val feed = Input()
                val library = LiveRecordStore(root, recordOwner, setOf(recordStation)) { active }
                val session = LiveRecordRun(recordRoot, recordStation, 6, seed, library, listOf(programme), feed,
                    clock = { now + 5000L * feed.tick }, current = { active })
                feed.override = { url -> when {
                    failure == "retired" && url.endsWith(".ts") -> { active = false; recordPackets() }
                    failure == "media" && url.endsWith(".ts") -> ByteArray(56)
                    failure == "encrypted" -> (recordList() + "#EXT-X-KEY:METHOD=AES-128,URI=key").toByteArray()
                    failure == "sequence" -> recordList(80).toByteArray()
                    failure == "stale" -> if (url == recordRoot) recordList().toByteArray() else null
                    failure == "end" -> (recordList() + "#EXT-X-ENDLIST").toByteArray()
                    else -> null
                } }
                var mounts = 0
                session.run(approved = failure != "permission", ready = { mounts++ }, pause = { check(feed.tick++ < 12) })
                assertEquals(failure, if (failure == "stale") 1 else 0, mounts)
                if (failure == "permission") assertTrue(feed.requests.isEmpty())
                assertTrue(failure, feed.closed)
                assertTrue(failure, root.walk().none { it.extension == "ts" })
                assertTrue(failure, session.status.value.problem != null)
            } finally { root.deleteRecursively() }
        }
    }

    @Test fun foregroundGuideRuleStartsAndFinishesOneCapture() = runBlocking {
        val root = Files.createTempDirectory("record-rule").toFile()
        try {
            val feed = Input()
            val library = LiveRecordStore(root, recordOwner, setOf(recordStation)) { true }
            val air = programme.copy(endMs = now + 15_000)
            val next = programme.copy(startMs = air.endMs, occurrence = LiveGuideOccurrence(recordStation, guideDigest("new")))
            assertTrue(library.changeRule(LiveRecordRule.from(air, LiveRecordMode.ONCE)!!, true, now))
            val session = LiveRecordRun(recordRoot, recordStation, 6, seed, library, listOf(air, next), feed,
                clock = { now + 5000L * feed.tick }, current = { true })
            session.run(true, ready = {}, pause = { if (++feed.tick == 6) session.stop() })
            val clip = library.saved(now + 30_000).single()
            assertEquals(recordEvent, clip.event)
            assertEquals(15_375L, clip.durationMs)
            assertTrue(feed.closed)
        } finally { root.deleteRecursively() }
    }

    @Test fun invalidFirstSegmentCannotReportASavedClipAndCleanStopKeepsOnlyCompletedBytes() = runBlocking {
        for (invalid in listOf(true, false)) {
            val root = Files.createTempDirectory("record-end").toFile()
            try {
                var mounted = true
                val feed = Input()
                if (invalid) feed.override = { url -> if (url.endsWith(".ts")) ByteArray(376) else null }
                val library = LiveRecordStore(root, recordOwner, setOf(recordStation)) { true }
                val session = LiveRecordRun(recordRoot, recordStation, 6, seed, library, listOf(programme), feed,
                    clock = { now }, current = { mounted })
                session.save(true)
                session.run(true, ready = {}, pause = { mounted = false })
                val expected = if (invalid) 0 else 1
                assertEquals(expected, library.saved(now).size)
                assertEquals(expected, session.status.value.saved)
            } finally { root.deleteRecursively() }
        }
    }

    @Test fun stoppingTheCurrentCaptureDoesNotDisarmTheNextProgramme() = runBlocking {
        val root = Files.createTempDirectory("record-stop").toFile()
        try {
            val feed = Input()
            val library = LiveRecordStore(root, recordOwner, setOf(recordStation)) { true }
            val first = programme.copy(endMs = now + 15_000)
            val next = programme.copy(startMs = first.endMs, occurrence = LiveGuideOccurrence(recordStation, guideDigest("next")))
            for (row in listOf(first, next)) assertTrue(library.changeRule(LiveRecordRule.from(row, LiveRecordMode.ONCE)!!, true, now))
            val session = LiveRecordRun(recordRoot, recordStation, 6, seed, library, listOf(first, next), feed,
                clock = { now + 5000L * feed.tick }, current = { true })
            session.run(true, ready = {}, pause = {
                when (++feed.tick) {
                    1 -> session.save(false)
                    5 -> session.stop()
                }
            })
            val clips = library.saved(now + 30_000).associate { it.event to it.durationMs }
            assertEquals(mapOf(recordEvent to 5125L, guideDigest("next") to 10_250L), clips)
        } finally { root.deleteRecursively() }
    }

    @Test fun manualStopAcrossAProgrammeBoundaryDoesNotStartARuleForTheSameShow() = runBlocking {
        val root = Files.createTempDirectory("record-stop-boundary").toFile()
        try {
            val feed = Input()
            val library = LiveRecordStore(root, recordOwner, setOf(recordStation)) { true }
            val first = programme.copy(endMs = now + 5000L)
            val next = programme.copy(startMs = first.endMs, occurrence = LiveGuideOccurrence(recordStation, guideDigest("next")))
            assertTrue(library.changeRule(LiveRecordRule.from(next, LiveRecordMode.ONCE)!!, true, now))
            val session = LiveRecordRun(recordRoot, recordStation, 6, seed, library, listOf(first, next), feed,
                clock = { now + 5000L * feed.tick }, current = { true })
            session.save(true)
            session.run(true, ready = {}, pause = {
                when (++feed.tick) {
                    2 -> session.save(false)
                    5 -> session.stop()
                }
            })
            val clips = library.saved(now + 30_000)
            assertEquals(1, clips.size)
            assertEquals(10_250L, clips.single().durationMs)
        } finally { root.deleteRecursively() }
    }

    @Test fun cancellingAnActiveRuleStopsAtTheLastCommittedSegment() = runBlocking {
        val root = Files.createTempDirectory("record-cancel").toFile()
        try {
            val feed = Input()
            val library = LiveRecordStore(root, recordOwner, setOf(recordStation)) { true }
            val rule = requireNotNull(LiveRecordRule.from(programme, LiveRecordMode.ONCE))
            assertTrue(library.changeRule(rule, true, now))
            val session = LiveRecordRun(recordRoot, recordStation, 6, seed, library, listOf(programme), feed,
                clock = { now + 5000L * feed.tick }, current = { true })
            session.run(true, ready = {}, pause = {
                when (++feed.tick) {
                    1 -> assertTrue(library.changeRule(rule, false, now + 5000L))
                    3 -> session.stop()
                }
            })
            assertEquals(5125L, library.saved(now + 30_000).single().durationMs)
        } finally { root.deleteRecursively() }
    }

    @Test fun aDelayedOrUndatedSegmentMustNotLeakADeniedProgrammeIntoTheNextSlot() = runBlocking {
        val denied = programme.copy(startMs = now - 90_000, endMs = now, recordingDenied = true)
        for (offset in listOf(null, -20_000L, -7_000L, -2_000L)) {
            val root = Files.createTempDirectory("record-rights").toFile()
            try {
                val feed = Input()
                val library = LiveRecordStore(root, recordOwner, setOf(recordStation)) { true }
                val date = offset?.let { java.time.Instant.ofEpochMilli(now + it - 5125) }
                val body = recordList().replace("6.000", "5.125").replaceFirst("#EXTINF:",
                    if (date == null) "#EXTINF:" else "#EXT-X-PROGRAM-DATE-TIME:$date\n#EXTINF:")
                feed.override = { url -> if (url == recordRoot) body.toByteArray() else null }
                val first = LiveRecordPlaylist.parse(recordRoot, body)!!.entries.last()
                val session = LiveRecordRun(recordRoot, recordStation, 6, first, library, listOf(denied, programme), feed,
                    clock = { now + 10_000L }, current = { true })
                session.save(true)
                session.run(true, ready = {}, pause = { session.stop() })
                assertTrue("offset $offset", library.saved(now + 30_000L).isEmpty())
                assertEquals("offset $offset", listOf(recordRoot), feed.requests)
            } finally { root.deleteRecursively() }
        }
    }

    @Test fun conflictingOrMalformedWirePermissionsFailClosed() {
        fun allowed(name: String, vararg values: String) = liveRecordResponse(recordRoot, recordRoot, 200, "video/mp2t",
            mapOf(name to values.toList()), false, false)
        assertTrue(allowed("X-Recordable", "true"))
        assertTrue(allowed("X-No-Recording", "false"))
        assertFalse(allowed("X-Recordable", "true", "false"))
        assertFalse(allowed("X-Allow-Recording", "false"))
        assertFalse(allowed("X-Allow-Recording", "unknown"))
        assertFalse(allowed("X-No-Recording", "true"))
        assertFalse(allowed("X-Max-Connections", "0"))
        assertFalse(allowed("X-Encrypted", "true"))
    }

    @Test fun wireStatusContentAndCookiesAreIndependentlyChecked() {
        fun accepted(code: Int = 200, mime: String = "video/mp2t", headers: Set<String> = emptySet(),
                     final: String = recordRoot, prior: Boolean = false) =
            liveRecordResponse(recordRoot, final, code, mime, headers.associateWith { listOf("") }, prior, false)
        assertTrue(accepted())
        assertFalse(accepted(302))
        assertFalse(accepted(206))
        assertFalse(accepted(mime = "text/html"))
        assertFalse(accepted(final = recordRoot + "x"))
        assertFalse(accepted(prior = true))
        for (name in listOf("set-cookie", "WWW-Authenticate", "Content-Range", "Location", "Set-Cookie2",
            "X-Recordable", "X-Allow-Recording", "X-Allow-Time-Shift", "X-No-Recording")) {
            assertFalse(name, accepted(headers = setOf(name)))
        }
    }
}

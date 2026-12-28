package com.vortx.android.iptv

import com.vortx.android.data.ContinueWatchingOwner
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.file.Files
import org.junit.After
import org.junit.Assert.*
import org.junit.Test

internal val recordOwner = ContinueWatchingOwner("adult-profile", "slot-synthetic-alpha", "account.viewer", true, 9)
internal val recordStation = guideDigest("station")
internal val recordEvent = guideDigest("episode")

class LiveRecordStoreTest {
    private val root = Files.createTempDirectory("synthetic-tv").toFile()
    private val media = recordPackets()
    private var active = true
    private val now = 1_800_000_000_000L
    private fun store(owner: ContinueWatchingOwner = recordOwner, visible: Set<String> = setOf(recordStation),
                      limits: LiveRecordLimits = LiveRecordLimits()) =
        LiveRecordStore(root, owner, visible, limits) { active }
    private fun entry(n: Long) = LiveRecordPlaylist.Entry(n, "https://watch.example/private/$n.ts", 5000)
    @After fun cleanup() { root.deleteRecursively() }

    @Test fun rollingReplayRetainsWholeSegmentsThroughRepeatedRolloverAndPurgesOnClose() {
        for (limits in listOf(LiveRecordLimits(rollingMs = 15_000), LiveRecordLimits(rollingBytes = 3L * media.size))) {
            val library = store(limits = limits)
            library.buffer(recordStation, 5).use { buffer ->
                repeat(25) { n ->
                    buffer.append(entry(n.toLong()), media)
                    val list = buffer.open("index.m3u8").use { it.readBytes().decodeToString() }
                    assertTrue(list.contains("#EXT-X-MEDIA-SEQUENCE:${maxOf(0, n - 2)}\n"))
                    assertEquals(minOf(n + 1, 3), list.lines().count { it.endsWith(".ts") })
                    assertEquals(minOf(n + 1, 3) * 5000L, buffer.durationMs)
                    assertFalse(list.contains("example"))
                    assertArrayEquals(media, buffer.open("$n.ts").use { it.readBytes() })
                    if (n >= 3) assertThrows(Exception::class.java) { buffer.open("${n - 3}.ts") }
                }
                assertThrows(Exception::class.java) { buffer.open("../24.ts") }
                assertThrows(Exception::class.java) { buffer.append(entry(26), media) }
                assertThrows(Exception::class.java) { buffer.append(entry(25), media.copyOf(1)) }
            }
            assertTrue(root.walk().none { it.extension == "ts" })
        }
    }

    @Test fun savingDuringPlaybackIsPrivateCappedAndReopensOnlyForTheSameViewer() {
        val limits = LiveRecordLimits(savedBytes = 2L * media.size)
        val library = store(limits = limits)
        library.buffer(recordStation, 5).use { buffer ->
            buffer.append(entry(20), media)
            buffer.start(recordEvent, recordEvent, now)
            buffer.append(entry(21), media)
            buffer.append(entry(22), media)
            assertEquals(15_000L, buffer.durationMs)
            assertTrue(buffer.recording)
            assertTrue(library.saved(now).isEmpty())
            assertThrows(RecordingFull::class.java) { buffer.append(entry(23), media) }
            buffer.finish()
            assertFalse(buffer.recording)
        }
        val clip = library.saved(now).single()
        assertEquals(10_000L, clip.durationMs)
        assertArrayEquals(media + media, library.file(clip, now)!!.readBytes())
        assertTrue(root.walk().none { f -> listOf("viewer", "adult-profile", "watch.example", "slot-synthetic-alpha").any { it in f.name } })
        for (other in listOf(recordOwner.copy(profileId = "other"), recordOwner.copy(principal = "account.other"),
            recordOwner.copy(accountSlot = "slot-b"))) {
            assertTrue(store(other).saved(now).isEmpty())
            assertNull(store(other).file(clip, now))
        }
        assertTrue(store(visible = emptySet()).saved(now).isEmpty())
        assertFalse(store(visible = emptySet()).delete(clip, now))
        assertNull(store(visible = emptySet()).file(clip, now))
        assertEquals(clip, store(recordOwner.copy(revision = 10)).saved(now).single())
        assertTrue(library.delete(clip, now))
        assertTrue(library.saved(now).isEmpty())
    }

    @Test fun readersAlreadyOpenedCannotContinueAfterRevocationOrClose() {
        val library = store()
        library.buffer(recordStation, 5).use { buffer ->
            buffer.append(entry(0), media)
            buffer.open("0.ts").use { input ->
                assertEquals(0x47, input.read())
                active = false
                assertThrows(Exception::class.java) { input.read(ByteArray(4)) }
            }
            active = true
            buffer.open("index.m3u8").use { input ->
                buffer.close()
                assertThrows(Exception::class.java) { input.read() }
            }
        }
    }

    @Test fun staleOwnerCannotOpenOrPublishAfterRevocationAndProfileRetirement() {
        val library = store()
        library.buffer(recordStation, 5).use { buffer ->
            buffer.start(recordEvent, recordEvent, now)
            buffer.append(entry(0), media)
            active = false
            assertThrows(Exception::class.java) { buffer.open("0.ts") }
            assertThrows(Exception::class.java) { buffer.append(entry(1), media) }
        }
        active = true
        assertTrue(library.saved(now).isEmpty())
        library.buffer(recordStation, 5).use { buffer ->
            buffer.start(recordEvent, recordEvent, now)
            buffer.append(entry(0), media)
            buffer.finish()
        }
        assertTrue(library.saved(now).isNotEmpty())
        LiveRecordStore.retire(root, recordOwner.profileId)
        assertTrue(store().saved(now).isEmpty())
        assertThrows(Exception::class.java) { library.buffer(recordStation, 5) }
        assertThrows(Exception::class.java) { store(visible = emptySet()).buffer(recordStation, 5) }
        assertThrows(Exception::class.java) { store(recordOwner.copy(usesEngineHistory = false)) }
    }

    @Test fun interruptedBuffersArePurgedOnReopeningWithoutDeletingAnActiveReader() {
        val library = store()
        val interrupted = File(library.directory, "pending-interrupted").apply { mkdir() }
        File(interrupted, "0.ts").writeBytes(media)
        store()
        assertFalse(interrupted.exists())
        library.buffer(recordStation, 5).use { buffer ->
            buffer.append(entry(0), media)
            store()
            assertArrayEquals(media, buffer.open("0.ts").use { it.readBytes() })
            assertThrows(Exception::class.java) { store().buffer(recordStation, 5) }
        }
        assertThrows(Exception::class.java) { store(recordOwner.copy(principal = "account.signed-out")) }
    }

    @Test fun localExportStopsOnRevocationOrTruncation() {
        val bytes = ByteArray(200_000) { (it % 255).toByte() }
        val success = ByteArrayOutputStream()
        copyLiveRecording(bytes.inputStream(), success, bytes.size.toLong()) { true }
        assertArrayEquals(bytes, success.toByteArray())
        val cancelled = ByteArrayOutputStream()
        assertThrows(Exception::class.java) {
            copyLiveRecording(bytes.inputStream(), cancelled, bytes.size.toLong()) { cancelled.size() == 0 }
        }
        assertTrue(cancelled.size() < bytes.size)
        assertThrows(Exception::class.java) {
            copyLiveRecording(bytes.inputStream(), ByteArrayOutputStream(), bytes.size + 1L) { true }
        }
    }

    @Test fun retentionAndMissingMediaDoNotPublishGhosts() {
        val library = store()
        fun capture() = library.buffer(recordStation, 5).use { buffer ->
            buffer.start(recordEvent, recordEvent, now)
            buffer.append(entry(1), media)
            buffer.finish()
        }
        capture()
        val clip = library.saved(now).single()
        val file = requireNotNull(library.file(clip, now))
        assertTrue(library.saved(now + 7L * 86_400_000).isEmpty())
        assertFalse(file.exists())
        capture()
        val next = library.saved(now).single()
        library.file(next, now)!!.delete()
        assertNull(library.file(next, now))
        assertTrue(library.saved(now).isEmpty())
    }

    @Test fun breaksAreLocalBoundedAndNeverAlterASavedTransport() {
        val library = store()
        val marks = listOf(LiveRecordBreak(0, 1200), LiveRecordBreak(1200, 3200))
        assertEquals(marks.last(), LiveRecordBreak.active(marks, 1200, 5000))
        assertNull(LiveRecordBreak.active(marks, 3200, 5000))
        assertNull(LiveRecordBreak.active(marks, 0, 3000))
        val invalid = listOf(listOf(LiveRecordBreak(-1, 1)), listOf(LiveRecordBreak(1, 1)),
            listOf(LiveRecordBreak(10, 5)), listOf(LiveRecordBreak(2, 5000)),
            marks.reversed(), listOf(marks.first(), LiveRecordBreak(1199, 2000)),
            (0L..64L).map { LiveRecordBreak(it, it + 1) })
        library.buffer(recordStation, 5).use { buffer ->
            buffer.start(recordEvent, recordEvent, now)
            buffer.append(entry(0), media)
            buffer.finish()
        }
        val clip = library.saved(now).single()
        val file = library.file(clip, now)!!
        for (bad in invalid) {
            assertFalse(LiveRecordBreak.valid(bad, clip.durationMs))
            assertNull(LiveRecordBreak.active(bad, 0, clip.durationMs))
            assertThrows(Exception::class.java) { library.breaks(clip, now, bad) }
        }
        assertEquals(marks, library.breaks(clip, now, marks))
        assertEquals(marks, store().breaks(clip, now))
        assertArrayEquals(media, file.readBytes())
        assertThrows(Exception::class.java) { store(recordOwner.copy(profileId = "other")).breaks(clip, now) }
        assertThrows(Exception::class.java) { store(visible = emptySet()).breaks(clip, now) }
        active = false
        assertThrows(Exception::class.java) { library.breaks(clip, now, emptyList()) }
        active = true
        fun sidecar() = library.directory.listFiles()!!.single { it.extension == "breaks" }
        val sidecar = sidecar()
        library.breaks(clip, now, emptyList())
        assertFalse(sidecar.exists())
        library.breaks(clip, now, marks)
        sidecar.appendText("\n0,42")
        assertTrue(library.breaks(clip, now).isEmpty())
        assertArrayEquals(media, library.file(clip, now)!!.readBytes())
        library.breaks(clip, now, marks)
        val previous = file.lastModified()
        assertTrue(file.setLastModified(previous - 10000))
        assertTrue(library.breaks(clip, now).isEmpty())
        assertThrows(Exception::class.java) { library.breaks(clip, now, marks, previous) }
        library.breaks(clip, now, marks)
        assertTrue(library.delete(clip, now))
        assertFalse(sidecar.exists())
        assertThrows(Exception::class.java) { library.breaks(clip, now) }
    }
}

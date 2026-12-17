package com.vortx.android.downloads

import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.ServerOriginalReference
import com.vortx.android.player.subtitles.ViewerSubtitleFile
import java.io.File
import java.nio.file.Files
import java.util.UUID
import org.junit.Assert.*
import org.junit.Test

class DownloadCaptionsTest {
    private val owner = ServerDownloads.owner("test-account", "adult")
    private val other = ServerDownloads.owner("test-account", "second")
    private val ref = ServerOriginalReference(owner, ServerDownloads.digest("edition1"))
    private val id = UUID.randomUUID().toString()
    private val row = DownloadRecord(id = id, contentId = "fixture", videoId = "fixture:1:2", name = "Private name",
        type = "series", season = 1, episode = 2, remoteURL = ServerDownloads.MARKER, serverOriginal = ref,
        bytesTotal = 80, bytesDone = 80, localFilename = id + ".mkv", state = DownloadState.COMPLETED)
    private val file = ViewerSubtitleFile.load("1\n00:00:00,100 --> 00:00:01,000\nA &amp; B\n".toByteArray(),
        "my-personal-file.srt") as ViewerSubtitleFile.Result.Loaded

    private fun inDirectory(block: (File) -> Unit) {
        val root = Files.createTempDirectory("caption-fixture").toFile().canonicalFile
        try { block(root) } finally { root.deleteRecursively() }
    }

    @Test fun onlyCompletedAndVerifiedOriginalsCanHaveCaptions() = inDirectory { base ->
        assertNull(DownloadCaptions.slot(base, row, null, "media"))
        assertNull(DownloadCaptions.slot(base, row, other, "media"))
        for (bad in listOf(row.copy(remoteURL = "file:///other", serverOriginal = null),
            row.copy(remoteURL = ServerDownloads.RECOVERED), row.copy(headers = mapOf("x" to "y")),
            row.copy(state = DownloadState.PAUSED), row.copy(bytesDone = 79), row.copy(transferGeneration = "pending"),
            row.copy(id = "../bad"), row.copy(localFilename = "../bad"), row.copy(serverOriginal = ref.copy(edition = "bad")))) {
            assertNull(DownloadCaptions.slot(base, bad, owner, "media"))
        }
        assertTrue(base.listFiles().orEmpty().isEmpty())
    }

    @Test fun saveIsExplicitBoundAndRevocable() = inDirectory { base ->
        val slot = requireNotNull(DownloadCaptions.slot(base, row, owner, "media"))
        val initial = slot.revision.value
        assertFalse(slot.exists())
        assertFalse(slot.keep(file, initial) { false })
        assertFalse(slot.exists())
        assertTrue(slot.keep(file, initial) { true })
        val saved = slot.revision.value
        assertNotEquals(saved, initial)
        val stored = base.walkTopDown().single { it.isFile }
        assertFalse(stored.name.contains("fixture"))
        assertFalse(stored.readText().contains("my-personal-file"))
        val reopened = requireNotNull(DownloadCaptions.slot(base, row, owner, "media"))
        assertArrayEquals(file.srtBytes(), reopened.read(saved) { true }?.srtBytes())
        assertNull(reopened.read(saved) { false })
        assertNull(reopened.read(initial) { true })
        assertFalse(reopened.forget(initial) { true })
        assertFalse(reopened.forget(saved) { false })
        var checks = 0
        assertFalse(slot.keep(file, saved) { ++checks == 1 })
        assertEquals(2, checks)
        assertNotNull(reopened.read(saved) { true })
        assertTrue(slot.keep(file, saved) { true })
        assertNull(reopened.read(saved) { true })
        val replaced = slot.revision.value
        for (changed in listOf(row.copy(videoId = "other"), row.copy(addedAt = row.addedAt + 1),
            row.copy(serverOriginal = ref.copy(edition = ServerDownloads.digest("edition2"))))) {
            assertNull(DownloadCaptions.slot(base, changed, owner, "media")?.read(replaced) { true })
        }
        assertNull(DownloadCaptions.slot(base, row, owner, "new-media")?.read(replaced) { true })
        assertTrue(reopened.forget(replaced) { true })
        assertNotEquals(replaced, slot.revision.value)
        assertFalse(slot.exists())
        assertFalse(slot.keep(file, saved) { true })
    }

    @Test fun savedTextIsAlwaysPlainEvenWhenPickedFromWebVttOrStyledDialogue() = inDirectory { base ->
        val slot = requireNotNull(DownloadCaptions.slot(base, row, owner, "media"))
        val dialogue = "[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n" +
            "Dialogue: 0,0:00:00.10,0:00:01.00,Default,Private,0,0,0,,{\\i1}Hello\n"
        for ((suffix, text) in listOf(
            "vtt" to "WEBVTT\n\nNOTE Private\n\n00:00.100 --> 00:01.000\n<i>Hello</i>\n",
            "ass" to dialogue, "ssa" to dialogue,
        )) {
            val picked = ViewerSubtitleFile.load(text.toByteArray(), "Private.$suffix") as ViewerSubtitleFile.Result.Loaded
            val prior = slot.revision.value
            assertFalse(slot.keep(picked, prior) { false })
            assertTrue(suffix, slot.keep(picked, prior) { true })
            val saved = requireNotNull(slot.read(slot.revision.value) { true })
            assertEquals(ViewerSubtitleFile.Format.SRT, saved.format)
            assertArrayEquals(picked.srtBytes(), saved.srtBytes())
            assertEquals("Hello", saved.cues.single().text)
            assertFalse(base.walkTopDown().single { it.isFile }.readText().contains("Private"))
            assertFalse(slot.keep(picked, prior) { true })
        }
    }

    @Test fun profileAndRecordCleanupRevokeOnlyTheirOwnFile() = inDirectory { base ->
        val next = UUID.randomUUID().toString()
        val sibling = row.copy(id = next, localFilename = next + ".mkv")
        val otherRow = row.copy(serverOriginal = ref.copy(owner = other))
        val slots = listOf(row, sibling, otherRow).map {
            requireNotNull(DownloadCaptions.slot(base, it, it.serverOriginal?.owner, "media"))
        }
        slots.forEach { assertTrue(it.keep(file, it.revision.value) { true }) }
        val versions = slots.map { it.revision.value }
        DownloadCaptions.remove(base, row)
        assertNotEquals(versions[0], slots[0].revision.value)
        assertFalse(slots[0].exists())
        assertTrue(slots[1].exists())
        DownloadCaptions.removeViewer(base, owner)
        assertNotEquals(versions[1], slots[1].revision.value)
        assertFalse(slots[1].exists())
        assertNotNull(slots[2].read(versions[2]) { true })
        val unrelated = File(base, "download-captions/other.data").apply { writeText("untouched") }
        DownloadCaptions.prune(base, emptyList())
        assertFalse(slots[2].exists())
        assertEquals("untouched", unrelated.readText())
    }

    @Test fun fileIdentityMustSurviveStagingAndTheViewerCanNeverReopenARedirectedDirectory() = inDirectory { base ->
        var checks = 0
        val slot = requireNotNull(DownloadCaptions.slot(base, row, owner, "media") { ++checks == 1 })
        assertFalse(slot.keep(file, slot.revision.value) { true })
        assertEquals(2, checks)
        val dir = File(base, "download-captions")
        assertTrue(dir.delete())
        val target = File(base, "unrelated").apply { mkdir() }
        Files.createSymbolicLink(dir.toPath(), target.toPath())
        val otherSlot = requireNotNull(DownloadCaptions.slot(base, row, owner, "media"))
        assertFalse(otherSlot.keep(file, otherSlot.revision.value) { true })
        assertTrue(target.listFiles().orEmpty().isEmpty())
    }

    @Test fun damagedAndRedirectedFilesCannotBecomeSubtitles() = inDirectory { base ->
        val slot = requireNotNull(DownloadCaptions.slot(base, row, owner, "media"))
        assertTrue(slot.keep(file, slot.revision.value) { true })
        val stored = base.walkTopDown().single { it.isFile }
        val saved = slot.revision.value
        stored.appendText("corrupt")
        assertNull(slot.read(saved) { true })
        java.io.RandomAccessFile(stored, "rw").use { it.setLength(8_388_608L + 33) }
        assertNull(slot.read(saved) { true })
        val outside = File(base, "outside").apply { writeText("keep") }
        assertTrue(stored.delete())
        Files.createSymbolicLink(stored.toPath(), outside.toPath())
        assertNull(slot.read(saved) { true })
        assertFalse(slot.keep(file, saved) { true })
        assertFalse(slot.forget(saved) { true })
        DownloadCaptions.removeViewer(base, owner)
        assertEquals("keep", outside.readText())
        assertTrue(Files.isSymbolicLink(stored.toPath()))
    }
}

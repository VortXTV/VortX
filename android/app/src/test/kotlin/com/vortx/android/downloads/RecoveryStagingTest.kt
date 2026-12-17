package com.vortx.android.downloads

import java.io.File
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.attribute.BasicFileAttributes
import org.junit.Assert.*
import org.junit.Test

class RecoveryStagingTest {
    private fun fixture(block: (File, File, File, RecoveryStaging) -> Unit) {
        val root = Files.createTempDirectory("repair-staging").toFile()
        val mp4 = File(root, "video.mp4.reclaiming")
        val mkv = File(root, "video.mkv.reclaiming")
        val original = File(root, "original")
        try {
            mp4.writeText("independent copy")
            original.writeText("do not touch")
            fun identity(file: File) =
                Files.readAttributes(file.toPath(), BasicFileAttributes::class.java, NOFOLLOW_LINKS).fileKey()
            val held = checkNotNull(identity(mp4))
            RecoveryStaging(mp4, mkv) { it.exists() && identity(it) == held }.use { stage ->
                block(mp4, mkv, original, stage)
            }
            assertEquals("do not touch", original.readText())
        } finally {
            root.deleteRecursively()
        }
    }

    @Test fun acceptsOnlyWholePositiveLengthsIncludingASystemInferredExactLength() {
        val size = (3L shl 30) + 17
        assertTrue(RecoveryDocument.wholeFile(size, 0, size, size))
        assertTrue(RecoveryDocument.wholeFile(size, 0, -1, size))
        assertFalse(RecoveryDocument.wholeFile(size, 1, size, size))
        assertFalse(RecoveryDocument.wholeFile(size, 0, size - 1, size))
        assertFalse(RecoveryDocument.wholeFile(size, 0, -1, -1))
        assertFalse(RecoveryDocument.wholeFile(-1, 0, -1, -1))
        assertFalse(RecoveryDocument.wholeFile(0, 0, 0, 0))
    }

    @Test fun changesOnlyThePrivateReclaimNameAndDropsUnpublishedBytes() {
        for (ext in listOf("mp4", "mkv")) fixture { mp4, mkv, _, stage ->
            assertFalse(stage.prepare("avi"))
            assertTrue(stage.prepare(ext))
            val path = if (ext == "mp4") mp4 else mkv
            assertEquals("independent copy", path.readText())
            assertTrue(stage.owned())
            stage.close()
            assertFalse(mp4.exists() || mkv.exists())
        }
    }

    @Test fun neverOverwritesOrUnlinksAReplacementEvenWhenAnAliasPointsAtTheSameDirectory() {
        fixture { mp4, mkv, original, stage ->
            Files.createSymbolicLink(mkv.toPath(), original.toPath())
            assertFalse(stage.prepare("mkv"))
            assertTrue(mp4.exists())
            assertTrue(Files.isSymbolicLink(mkv.toPath()))
            Files.move(mp4.toPath(), File(mp4.parentFile, "held").toPath())
            mp4.writeText("replacement")
            assertFalse(stage.owned())
            stage.close()
            assertEquals("replacement", mp4.readText())
        }
    }

    @Test fun aMissingOrReplacedFenceCanNeverPublishOrRemoveAnUnrelatedEntry() {
        for (mode in listOf("preexisting", "syncDenied", "replacement", "linked")) fixture { mp4, _, original, stage ->
            val media = File(mp4.parentFile, "video.mp4")
            val marker = File(mp4.parentFile, "video.mp4.repair-pending")
            if (mode == "preexisting") marker.writeText("unrelated")
            if (mode == "linked") Files.createSymbolicLink(marker.toPath(), original.toPath())
            var writes = 0
            val saved = RecoveryStaging.commit(mp4, media, File(mp4.parentFile, "video.mp4.part"), mp4.length(),
                current = stage::owned, writeIndex = {
                    writes++
                    if (mode == "replacement") {
                        Files.move(marker.toPath(), File(marker.parentFile, "retained").toPath())
                        marker.writeText("unrelated")
                    }
                    true
                }, rollback = { true },
                syncDirectory = { if (mode == "syncDenied") error("could not flush") })
            assertFalse(mode, saved)
            assertEquals(mode, if (mode == "replacement") 1 else 0, writes)
            assertFalse(media.exists())
            when (mode) {
                "preexisting", "replacement" -> assertEquals("unrelated", marker.readText())
                "linked" -> assertTrue(Files.isSymbolicLink(marker.toPath()))
                "syncDenied" -> assertFalse(marker.exists())
            }
        }
    }

    @Test fun restartReclaimsOnlyTheProvenFileAndOnlyRemovesAFenceAfterTheIndexIsClear() {
        for (mode in listOf("staged", "media", "staleIndex", "collision", "changed", "link", "alias",
            "stagedSubstitution", "mediaSubstitution", "markerSubstitution", "damagedMarker")) fixture { mp4, _, original, stage ->
            val media = File(mp4.parentFile, "video.mp4")
            val part = File(mp4.parentFile, "video.mp4.part")
            val marker = File(mp4.parentFile, "video.mp4.repair-pending")
            val afterRename = mode == "media" || mode == "mediaSubstitution"
            var flushes = 0
            assertFalse(RecoveryStaging.commit(mp4, media, part, mp4.length(), stage::owned,
                writeIndex = { afterRename }, rollback = { false },
                syncDirectory = { if (++flushes == 2) error("interrupted after rename") }))
            assertTrue(mode, RecoveryStaging.pending(media))
            val candidate = if (afterRename) media else mp4
            assertTrue(mode, candidate.isFile)
            when (mode) {
                "collision" -> media.writeText("unrelated")
                "changed" -> mp4.writeText("different data")
                "alias" -> Files.createLink(File(mp4.parentFile, "second").toPath(), mp4.toPath())
                "stagedSubstitution", "mediaSubstitution", "link" -> {
                    Files.move(candidate.toPath(), File(mp4.parentFile, "held").toPath())
                    if (mode == "link") Files.createSymbolicLink(candidate.toPath(), original.toPath())
                    else candidate.writeText("independent copy")
                }
                "markerSubstitution" -> {
                    val old = File(mp4.parentFile, "prior-marker")
                    Files.move(marker.toPath(), old.toPath())
                    Files.copy(old.toPath(), marker.toPath())
                }
                "damagedMarker" -> marker.writeText("foreign")
            }
            RecoveryStaging.cleanInterrupted(media, mp4, indexCleared = mode != "staleIndex")
            if (mode == "collision") assertEquals("unrelated", media.readText())
            val belonged = mode in listOf("staged", "media", "staleIndex", "collision")
            assertEquals(mode, !belonged, candidate.exists())
            assertEquals(mode, mode !in listOf("staged", "media"), RecoveryStaging.pending(media))
        }
    }

    @Test fun onlyACommittedIndexCanPromoteTheExactStagedBytes() {
        for (mode in listOf("accept", "indexFailure", "retired", "collision", "linked", "partial", "truncated",
            "swapped", "errorAfterIndex")) fixture { _, mkv, original, stage ->
            assertTrue(stage.prepare("mkv"))
            val media = File(mkv.parentFile, "video.mkv")
            val part = File(mkv.parentFile, "video.mkv.part")
            var owner = true
            var indexWrites = 0
            var rollbacks = 0
            val committed = RecoveryStaging.commit(mkv, media, part, mkv.length(),
                current = {
                    if (indexWrites > 0 && mode == "errorAfterIndex") error("viewer unavailable")
                    owner && stage.owned()
                },
                writeIndex = {
                    indexWrites++
                    assertFalse(media.exists())
                    when (mode) {
                        "retired" -> owner = false
                        "collision" -> media.writeText("existing")
                        "linked" -> Files.createSymbolicLink(media.toPath(), original.toPath())
                        "partial" -> part.writeText("in use")
                        "truncated" -> mkv.writeText("invalid")
                        "swapped" -> {
                            Files.move(mkv.toPath(), File(mkv.parentFile, "held").toPath())
                            mkv.writeText("other exact size")
                        }
                    }
                    mode != "indexFailure"
                }, rollback = { rollbacks++; true })
            assertEquals(mode, mode == "accept", committed)
            assertEquals(mode, 1, indexWrites)
            assertEquals(mode, if (mode == "accept") 0 else 1, rollbacks)
            assertFalse(RecoveryStaging.pending(media))
            stage.close()
            if (mode == "accept") assertEquals("independent copy", media.readText())
            if (mode == "collision") assertEquals("existing", media.readText())
            if (mode == "linked") assertTrue(Files.isSymbolicLink(media.toPath()))
            if (mode == "swapped") assertEquals("other exact size", mkv.readText()) else assertFalse(mkv.exists())
        }
    }
}

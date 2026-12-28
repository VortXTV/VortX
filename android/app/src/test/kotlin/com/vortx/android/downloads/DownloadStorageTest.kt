package com.vortx.android.downloads

import com.vortx.android.data.PlayerResourceReleaseGate
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.ServerOriginalReference
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.nio.file.Files
import java.util.UUID
import java.util.concurrent.atomic.AtomicInteger
import org.json.JSONArray
import org.junit.Assert.*
import org.junit.Test

class DownloadStorageTest {
    private val id = UUID.randomUUID().toString()
    private val row = DownloadRecord(id = id, contentId = "series", videoId = "series:1:2",
        type = "series", name = "Offline", season = 1, episode = 2, remoteURL = "vortx-local:completed",
        localFilename = "$id.mkv", state = DownloadState.COMPLETED, bytesTotal = 7L, bytesDone = 7L,
        qualityText = "1080p", isAtmos = true, seasonBoundary = null, episodeReleaseAtMs = 123L)
    private fun fixture(block: (File, File, File) -> Unit) {
        val root = Files.createTempDirectory("download-storage").toFile().canonicalFile
        try {
            val directory = File(root, "Downloads").apply { check(mkdir()) }
            block(directory, File(directory, row.localFilename), File(directory, row.localFilename + ".part"))
        } finally { root.deleteRecursively() }
    }

    @Test fun reviewSeparatesPhysicalBytesFromEstimatesAndMissingOrMovingFiles() = fixture { dir, media, part ->
        val missing = DownloadStorage.review(dir, row)
        assertEquals(DiskState.MISSING, missing.state)
        assertEquals(0L, missing.bytes)
        assertEquals(7L, missing.estimated)
        assertFalse(missing.canExport)
        val waiting = row.copy(state = DownloadState.QUEUED, bytesDone = 0L)
        assertEquals(DiskState.PENDING, DownloadStorage.review(dir, waiting).state)
        assertFalse(DownloadStorage.review(dir, waiting).canRemove)
        part.writeBytes(ByteArray(3))
        val progress = DownloadStorage.review(dir, waiting.copy(state = DownloadState.DOWNLOADING))
        assertEquals(DiskState.PARTIAL, progress.state)
        assertEquals(3L, progress.bytes)
        assertFalse(progress.canRemove)
        val paused = DownloadStorage.review(dir, waiting.copy(state = DownloadState.PAUSED))
        assertTrue(paused.canRemove)
        assertFalse(paused.canExport)
        assertTrue(part.delete())
        media.writeBytes(ByteArray(5))
        assertEquals(DiskState.PARTIAL, DownloadStorage.review(dir, row).state)
        assertFalse(DownloadStorage.review(dir, row).canExport)
        media.writeBytes(ByteArray(7))
        val full = DownloadStorage.review(dir, row)
        assertTrue(full.canExport)
        assertEquals(7L, full.bytes)
        assertEquals(DiskState.COMPLETE, full.state)
        assertNull(DownloadStorage.review(dir, row.copy(bytesTotal = 0, bytesDone = 0)).estimated)
        assertFalse(DownloadStorage.review(dir, row.copy(bytesTotal = 10)).canExport)
        assertFalse(DownloadStorage.review(dir, row.copy(transferGeneration = "live")).canRemove)
    }

    @Test fun refuseAliasesSiblingsPendingRepairsAmbiguousPairsAndSameSizeReplacement() = fixture { dir, media, part ->
        val other = File(dir.parentFile, "keep").apply { writeText("private") }
        fun refused(record: DownloadRecord = row) {
            val result = DownloadStorage.review(dir, record)
            assertEquals(DiskState.UNAVAILABLE, result.state)
            assertFalse(result.canRemove)
            assertFalse(result.canExport)
        }
        refused(row.copy(localFilename = "../keep"))
        refused(row.copy(id = "another"))
        Files.createSymbolicLink(media.toPath(), other.toPath())
        refused()
        Files.delete(media.toPath())
        Files.createLink(media.toPath(), other.toPath())
        refused()
        Files.delete(media.toPath())
        media.writeText("abcdefg")
        val review = DownloadStorage.review(dir, row)
        assertTrue(review.canExport)
        val replacement = File(dir, "replacement").apply { writeText("1234567") }
        assertTrue(replacement.renameTo(media))
        assertFalse(review.stillMatches(dir))
        Files.createSymbolicLink(part.toPath(), other.toPath())
        refused()
        Files.delete(part.toPath())
        part.writeText("both")
        refused()
        assertTrue(part.delete())
        for (suffix in listOf(".reclaiming", ".repair-pending")) {
            val marker = File(dir, row.localFilename + suffix).apply { writeText("pending") }
            refused()
            assertTrue(marker.delete())
        }
        assertEquals("private", other.readText())
    }

    @Test fun reversibleBinRoundTripsExactlyAndNeverAcceptsStaleOrRunningRows() = fixture { dir, media, _ ->
        media.writeText("abcdefg")
        val active = DownloadBin(listOf(row), emptyList())
        val entry = DownloadStorage.review(dir, row)
        val removed = checkNotNull(active.change(entry, DiskAction.REMOVE))
        assertTrue(removed.active.isEmpty())
        assertNull(removed.change(entry, DiskAction.REMOVE))
        assertNull(active.change(entry, DiskAction.PURGE))
        assertNull(DownloadBin(listOf(row.copy()), emptyList()).change(entry, DiskAction.REMOVE))
        assertNull(active.change(DownloadStorage.review(dir, row.copy(state = DownloadState.DOWNLOADING)), DiskAction.REMOVE))
        val encoded = checkNotNull(DownloadStore.indexBytes(removed.active, removed.removed)).decodeToString()
        val ids = mutableMapOf<String, String>()
        val restored = DownloadStore.decodeIndexForLoad(encoded, ids) {}
        assertEquals(setOf(id), ids.keys)
        assertEquals(listOf(row), restored)
        val binEntry = DownloadStorage.review(dir, row, removed = true)
        assertEquals(active, removed.change(binEntry, DiskAction.UNDO))
        assertEquals(DownloadBin(emptyList(), emptyList()), removed.change(binEntry, DiskAction.PURGE))
        assertEquals("abcdefg", media.readText())
        val invalid = JSONArray(encoded).apply { getJSONObject(0).put("state", "downloading") }
        assertTrue(runCatching { DownloadStore.decodeIndexRecords(invalid.toString()) }.isFailure)
        assertNull(DownloadStore.indexBytes(listOf(row), removed.removed))
    }

    @Test fun purgeRollsBackFailedIndexWritesAndNeverDeletesAnAddedSibling() = fixture { dir, media, part ->
        for (partial in listOf(false, true)) {
            val stopped = if (partial) row.copy(state = DownloadState.PAUSED) else row
            val owned = if (partial) part else media
            owned.writeText("offline")
            val before = DownloadBin(emptyList(), listOf(RemovedDownload(stopped, DownloadStorage.review(dir, stopped).witness)))
            fun inspect() = DownloadStorage.review(dir, stopped, removed = true)
            assertNull(before.commit(dir, inspect(), DiskAction.PURGE, { false }) { _, _ -> error("retired") })
            assertNull(before.commit(dir, inspect(), DiskAction.PURGE, { true }) { after, current ->
                assertTrue(current())
                assertTrue(after.removed.isEmpty())
                false
            })
            assertEquals("offline", owned.readText())
            val sibling = if (partial) media else part
            val snapshot = inspect()
            sibling.writeText("unrelated")
            assertNull(before.commit(dir, snapshot, DiskAction.PURGE, { true }) { _, _ -> error("ambiguous") })
            assertEquals("unrelated", sibling.readText())
            assertTrue(sibling.delete())
            val after = before.commit(dir, inspect(), DiskAction.PURGE, { true }) { _, current -> current() }
            assertEquals(DownloadBin(emptyList(), emptyList()), after)
            assertFalse(owned.exists())
        }
    }

    @Test fun aStaleRemovalOrRedirectedIndexCannotCommitEvenIfAFileLengthStillMatches() = fixture { dir, file, _ ->
        file.writeText("abcdefg")
        val before = DownloadBin(listOf(row), emptyList())
        val item = DownloadStorage.review(dir, row)
        val target = File(dir.parentFile, "private").apply { writeText("untouched") }
        for (name in listOf("index.json", "index.json.bak", "index.json.new")) {
            val alias = File(dir, name).toPath()
            Files.createSymbolicLink(alias, target.toPath())
            assertFalse(DownloadStorage.safeIndex(dir))
            Files.delete(alias)
        }
        assertTrue(DownloadStorage.safeIndex(dir))
        assertNull(before.commit(dir, item, DiskAction.REMOVE, { true }) { _, current ->
            check(File(dir, "new").apply { writeText("replacement") }.renameTo(file))
            current()
        })
        assertEquals("replacement", file.readText())
        assertEquals("untouched", target.readText())
    }

    @Test fun cancellationDuringPurgeAbortsBeforeUnlinkAndPreservesTheBinEntry() = fixture { dir, file, _ ->
        file.writeText("abcdefg")
        val before = DownloadBin(emptyList(), listOf(RemovedDownload(row, DownloadStorage.review(dir, row).witness)))
        var owner = true
        val item = DownloadStorage.review(dir, row, removed = true)
        val after = before.commit(dir, item, DiskAction.PURGE, { owner }) { _, current ->
            owner = false
            current()
        }
        assertNull(after)
        assertEquals("abcdefg", file.readText())
        assertEquals(row, before.removed.single().row)
    }

    @Test fun logicalChangesRecheckTheViewerAndSourceAfterIndexReadback() = fixture { dir, file, _ ->
        for (action in DiskAction.entries) {
            val active = DownloadBin(listOf(row), emptyList())
            val liveEntry = DownloadStorage.review(dir, row)
            val bin = if (action == DiskAction.REMOVE) active else checkNotNull(active.change(liveEntry, DiskAction.REMOVE))
            val entry = DownloadStorage.review(dir, row, removed = action != DiskAction.REMOVE)
            var owner = true
            var durable = bin
            assertNull(bin.commit(dir, entry, action, { owner }) { next, current ->
                check(current())
                durable = next
                if (action == DiskAction.PURGE) file.writeText("new occupant") else owner = false
                true
            })
            assertEquals(bin, durable)
        }
        assertEquals("new occupant", file.readText())
    }

    @Test fun completedRowsCannotBeRemovedByOldPendingQueueEvents() = withPeerIndexRow(row) {
        DownloadManager.cancel(row.id)
        assertSame(row, DownloadStore.record(row.id))
    }

    @Test fun failedIndexRepairAfterCommitCannotLeaveAnOrphanCleanupTarget() = fixture { dir, media, _ ->
        media.writeText("offline")
        val item = DownloadStorage.review(dir, row, removed = true)
        val bin = DownloadBin(emptyList(), listOf(RemovedDownload(row, item.witness)))
        var live = true
        var writes = 0
        assertThrows(IllegalStateException::class.java) {
            bin.commit(dir, item, DiskAction.PURGE, { live }) { after, checkCurrent ->
                writes++
                assertTrue(checkCurrent())
                live = false
                after.removed.isEmpty()
            }
        }
        assertEquals(2, writes)
        assertEquals("offline", media.readText())
        assertFalse(File(dir, media.name + ".reclaiming").exists())
    }

    @Test fun restartCannotAdoptAnEqualLengthReplacementOrOrphanedCompletedPartial() = fixture { dir, media, part ->
        part.writeText("offline")
        assertFalse(DownloadStorage.review(dir, row).canRemove)
        assertTrue(part.delete())
        media.writeText("offline")
        val active = DownloadBin(listOf(row), emptyList())
        val removed = checkNotNull(active.change(DownloadStorage.review(dir, row), DiskAction.REMOVE))
        val encoded = checkNotNull(DownloadStore.indexBytes(removed.active, removed.removed)).decodeToString()
        assertFalse(encoded.contains(dir.absolutePath))
        val loaded = mutableMapOf<String, String>()
        val restoredRow = DownloadStore.decodeIndexForLoad(encoded, loaded) {}.single()
        val restored = RemovedDownload(restoredRow, loaded.getValue(row.id))
        val bin = DownloadBin(emptyList(), listOf(restored))
        assertTrue(restored.review(dir).canRemove)
        val time = media.lastModified()
        val fresh = File(dir, "replacement").apply { writeText("another") }
        check(fresh.renameTo(media) && media.setLastModified(time))
        assertEquals(DiskState.UNAVAILABLE, restored.review(dir).state)
        for (action in listOf(DiskAction.UNDO, DiskAction.PURGE)) {
            assertNull(bin.commit(dir, DownloadStorage.review(dir, restoredRow, true), action, { true }) {
                _, _ -> error("substituted file")
            })
        }
        assertEquals("another", media.readText())
    }

    @Test fun interruptedPurgeCannotRecoverAnotherFileOrOverwriteAnOccupiedName() = fixture { dir, media, part ->
        media.writeText("offline")
        val item = RemovedDownload(row, DownloadStorage.review(dir, row).witness)
        val staged = File(dir, media.name + ".reclaiming")
        check(media.renameTo(staged))
        assertTrue(item.canRestore(media, staged))
        media.writeText("another")
        assertFalse(item.canRestore(media, staged))
        check(media.delete())
        part.writeText("working")
        assertFalse(item.canRestore(media, staged))
        check(part.delete())
        staged.writeText("another")
        assertFalse(item.canRestore(media, staged))
    }

    @Test fun playerCopyChecksItsOriginalViewerAndFileBeforeReviewOrRemoval() = fixture { dir, _, _ ->
        val file = File(dir, "$id.mp4").apply { writeBytes(ByteArray(64) { it.toByte() }) }
        val duration = 3_600_000L
        val owner = ServerDownloads.digest("viewer")
        val witness = checkNotNull(OfflineFile.witness(file, file.length()))
        val edition = ServerDownloads.digest(OfflineSource.MARKER, owner, id, "movie", "tt1234567", "tt1234567",
            file.length().toString(), duration.toString(), witness)
        val saved = DownloadRecord(id = id, type = "movie", name = "Movie", contentId = "tt1234567",
            videoId = "tt1234567", localFilename = file.name, remoteURL = OfflineSource.MARKER,
            bytesTotal = file.length(), bytesDone = file.length(), state = DownloadState.COMPLETED,
            serverOriginal = ServerOriginalReference(owner, edition, duration, witness))
        assertTrue(OfflineSource.visible(saved, owner))
        assertEquals(DiskState.UNAVAILABLE, DownloadStorage.review(dir, saved).state)
        val grant = OfflineOwner::class.java.getDeclaredField("installed").apply { isAccessible = true }
        val before = grant.get(null)
        val constructor = OfflineOwner::class.java.declaredConstructors.single { it.parameterCount == 2 }
            .apply { isAccessible = true }
        var live = true
        try {
            grant.set(null, constructor.newInstance(ServerDownloads.digest("another"), { true }))
            assertFalse(DownloadStorage.review(dir, saved).canRemove)
            grant.set(null, constructor.newInstance(owner, { live }))
            val review = DownloadStorage.review(dir, saved)
            assertTrue(review.canExport)
            val bin = DownloadBin(listOf(saved), emptyList())
            val removed = checkNotNull(bin.change(review, DiskAction.REMOVE))
            val item = removed.removed.single()
            live = false
            assertFalse(review.stillMatches(dir))
            assertFalse(item.review(dir).canRemove)
            live = true
            check(File(dir, "other").apply { writeBytes(ByteArray(64) { 9 }) }.renameTo(file))
            assertFalse(review.stillMatches(dir))
            assertFalse(DownloadStorage.review(dir, saved).canExport)
            assertNull(removed.commit(dir, item.review(dir), DiskAction.PURGE, { true }) { _, _ -> error("stale") })
            assertArrayEquals(ByteArray(64) { 9 }, file.readBytes())
            check(file.delete())
            val missing = DownloadStorage.review(dir, saved)
            assertEquals(DiskState.MISSING, missing.state)
            assertNull(bin.commit(dir, missing, DiskAction.REMOVE, { true }) { _, current ->
                file.writeText("new occupant")
                current()
            })
            assertEquals("new occupant", file.readText())
        } finally { grant.set(null, before) }
    }

    @Test fun aRecoveredImportStaysBoundToItsViewerAndKeepsTheOriginalEdition() = fixture { dir, file, _ ->
        val owner = ServerDownloads.owner("A", "owner")
        val recovered = row.copy(remoteURL = ServerDownloads.RECOVERED, serverOriginal = ServerOriginalReference(owner, "1".repeat(64)))
        file.writeText("fixture")
        val item = DownloadStorage.review(dir, recovered)
        assertTrue(item.canExport)
        val state = checkNotNull(DownloadBin(listOf(recovered), emptyList()).change(item, DiskAction.REMOVE))
        val stored = checkNotNull(DownloadStore.indexBytes(state.active, state.removed)).decodeToString()
        val after = DownloadStore.decodeIndexRecords(stored).single()
        assertTrue(ServerDownloads.visible(after, owner))
        assertFalse(ServerDownloads.visible(after, ServerDownloads.owner("A", "other")))
        assertEquals(recovered.serverOriginal, after.serverOriginal)
        assertEquals(recovered.episodeReleaseAtMs, after.episodeReleaseAtMs)
    }

    @Test fun decoderAndExportReadersBlockCleanupUntilEveryHolderReleases() {
        val gate = PlayerResourceReleaseGate()
        assertTrue(gate.retainDownload(id))
        assertTrue(gate.retainDownload(id))
        assertTrue(gate.beginConstruction())
        val another = checkNotNull(DownloadReaders.acquire(id))
        assertNull(DownloadReaders.exclusive(id) { true })
        gate.sessionDisposed()
        another.close()
        assertNull(DownloadReaders.exclusive(id) { true })
        gate.endConstruction()
        assertEquals(true, DownloadReaders.exclusive(id) {
            assertNull(DownloadReaders.acquire(id))
            assertNull(DownloadReaders.exclusive(id) { true })
            true
        })
        assertFalse(gate.retainDownload(id))
        assertTrue(runCatching { DownloadReaders.exclusive(id) { error("fail") } }.isFailure)
        checkNotNull(DownloadReaders.acquire(id)).close()
    }

    @Test fun localPickerRejectsAmbiguousTreeIdsAndDoesNotAcceptAdjacentOrOtherVolumes() {
        for (root in listOf("primary:Movies", "A123-4B56:Clips/Local", "primary:Video collection")) {
            assertTrue(root, DownloadExport.allowedFolder(root))
            assertTrue(DownloadExport.exactChild(root, "clip.mkv", "$root/clip.mkv"))
            assertFalse(DownloadExport.exactChild(root, "clip.mkv", "$root/sub/clip.mkv"))
            assertFalse(DownloadExport.exactChild(root, "clip.mkv", "$root/other.mkv"))
        }
        for (root in listOf("", "-".repeat(36) + ":Movies", "primary:", "primary:..", "primary:./folder", "primary:Movies/../Music",
            "primary:Movies//Music", "primary:Android/data", "raw:/storage", "cloud:media", "primary:/server",
            "primary:Movies\\clips", "primary:Movies\u0000")) assertFalse(root, DownloadExport.allowedFolder(root))
    }

    private class TestOutput(
        var free: Long = Long.MAX_VALUE,
        val change: (ByteArray) -> ByteArray = { it },
    ) : DownloadExport.Output {
        val data = ByteArrayOutputStream()
        var synced = false
        var reads = 0
        override fun available() = free
        override fun write(buffer: ByteArray, count: Int) = data.write(buffer, 0, count)
        override fun sync() { synced = true }
        override fun size() = data.size().toLong()
        override fun reopen(): InputStream {
            check(synced)
            reads++
            return change(data.toByteArray()).inputStream()
        }
    }

    @Test fun destinationGuardChecksExactSpaceWithoutAddingLongsOrTrustingUnknownCapacity() = fixture { _, media, _ ->
        media.writeText("example")
        val limit = DownloadExport.MARGIN + 7
        for (free in listOf(-1L, 0L, limit - 1)) {
            val output = TestOutput(free)
            assertThrows(DownloadExport.NoSpace::class.java) { DownloadExport.copy(media, 7, output, { true }) }
            assertEquals(0, output.data.size())
        }
        assertFalse(DownloadExport.fits(Long.MAX_VALUE, Long.MAX_VALUE))
        val output = TestOutput(limit)
        DownloadExport.copy(media, 7, output, { true })
        assertEquals("example", output.data.toString())
        assertEquals(1, output.reads)
    }

    @Test fun copyChecksEveryByteAfterSyncAndRejectsShortOverlongAndSameSizeCorruption() = fixture { _, file, _ ->
        val original = ByteArray(540_319) { ((it * 31) % 251).toByte() }
        file.writeBytes(original)
        val size = original.size.toLong()
        val ok = TestOutput()
        val progress = mutableListOf<Int>()
        DownloadExport.copy(file, size, ok, { true }) { progress += it }
        assertEquals(100, progress.last())
        assertTrue(progress.zipWithNext().all { it.first <= it.second })
        assertArrayEquals(original, ok.data.toByteArray())
        for (bad in listOf(TestOutput { it.copyOf(it.size - 1) }, TestOutput { it + 0 },
            TestOutput { it.apply { this[130_001]++ } })) {
            assertTrue(runCatching { DownloadExport.copy(file, size, bad, { true }) }.isFailure)
            assertEquals(1, bad.reads)
        }
        for (expected in listOf(size - 1, size + 1, 0L)) {
            assertTrue(runCatching { DownloadExport.copy(file, expected, TestOutput(), { true }) }.isFailure)
        }
        assertArrayEquals(original, file.readBytes())
    }

    @Test fun staleOwnerCancellationAndDecliningSpacePreventPublication() = fixture { _, file, _ ->
        file.writeBytes(ByteArray(2_000_000) { it.toByte() })
        for (cut in listOf(0, 25, 80)) {
            val output = TestOutput()
            val progress = AtomicInteger()
            assertTrue(runCatching {
                DownloadExport.copy(file, file.length(), output, { progress.get() < cut }) { progress.set(it) }
            }.isFailure)
            assertTrue(progress.get() < 100)
            if (cut == 0) assertEquals(0, output.data.size())
        }
        val shrinking = TestOutput()
        assertThrows(DownloadExport.NoSpace::class.java) {
            DownloadExport.copy(file, file.length(), shrinking, { true }) { shrinking.free = 1 }
        }
        assertTrue(shrinking.data.size() < file.length())
    }
}

package com.vortx.android.downloads

import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import java.io.File
import java.nio.file.Files
import java.util.UUID
import org.junit.Assert.*
import org.junit.Test

class OfflineHomeInventoryTest {
    private val id = UUID.randomUUID().toString()
    private val row = DownloadRecord(id, "tt1234567", "tt1234567", "movie", "A movie",
        remoteURL = "vortx-local:completed", localFilename = "$id.mp4", bytesDone = 8, bytesTotal = 8,
        state = DownloadState.COMPLETED)

    @Test fun strayPartialOrPendingTransactionCannotBeReadyEvenWhenTheFinalLengthMatches() {
        val dir = Files.createTempDirectory("inventory").toFile()
        try {
            val file = dir.resolve(row.localFilename)
            file.writeBytes(ByteArray(8))
            fun ready() = DownloadStore.readyInventory(listOf(row), dir)
            assertEquals(listOf(row), ready())
            for (suffix in listOf(".part", ".reclaiming", RecoveryStaging.PENDING_SUFFIX)) {
                val pending = File(dir, file.name + suffix)
                pending.writeBytes(ByteArray(8))
                assertTrue("pending $suffix", ready().isEmpty())
                assertTrue(pending.delete())
            }
        } finally { dir.deleteRecursively() }
    }

    @Test fun aLegacySizeCannotHideAChangedOrTruncatedCopy() {
        val dir = Files.createTempDirectory("inventory").toFile()
        try {
            dir.resolve(row.localFilename).writeBytes(ByteArray(6))
            assertTrue(DownloadStore.readyInventory(listOf(row.copy(bytesTotal = 0)), dir).isEmpty())
            assertEquals(1, DownloadStore.readyInventory(listOf(row.copy(bytesDone = 0, bytesTotal = 0)), dir).size)
        } finally { dir.deleteRecursively() }
    }

    @Test fun deletionRevokedAtCommitRestoresThePlayableCopy() {
        val dir = Files.createTempDirectory("remove-offline").toFile()
        try {
            val file = dir.resolve(row.localFilename)
            val staged = dir.resolve(file.name + ".reclaiming")
            val part = dir.resolve(file.name + ".part")
            file.writeBytes(ByteArray(8))
            val transaction = DownloadReclaimTransaction()
            assertEquals(DownloadReclaimTransaction.Result.INDEX_WRITE_FAILED_ROLLED_BACK,
                transaction.reclaim(file, staged, part) { false })
            assertEquals(listOf(row), DownloadStore.readyInventory(listOf(row), dir))
            assertEquals(DownloadReclaimTransaction.Result.RECLAIMED,
                transaction.reclaim(file, staged, part) { true })
            assertTrue(DownloadStore.readyInventory(listOf(row), dir).isEmpty())
            assertFalse(staged.exists())
        } finally { dir.deleteRecursively() }
    }

    @Test fun onlyExplicitlyConfirmedMissingCopiesCanBeForgottenWithoutTouchingAReplacement() {
        val dir = Files.createTempDirectory("missing-offline").toFile()
        try {
            val file = dir.resolve(row.localFilename)
            val part = dir.resolve(file.name + ".part")
            val staged = dir.resolve(file.name + ".reclaiming")
            val pending = dir.resolve(file.name + RecoveryStaging.PENDING_SUFFIX)
            var current = true
            var writes = 0
            fun forget(beforeCommit: () -> Unit = {}) = OfflineFile.forgetMissing(file, part, staged, { current }) { allowed ->
                beforeCommit()
                allowed().also { if (it) writes++ }
            }
            assertFalse(forget { current = false })
            current = true
            for (replacement in listOf(file, part, staged, pending)) {
                assertFalse(forget { replacement.writeBytes(byteArrayOf(42)) })
                assertFalse(forget())
                assertArrayEquals(byteArrayOf(42), replacement.readBytes())
                assertTrue(replacement.delete())
            }
            assertEquals(0, writes)
            assertTrue(forget())
            assertEquals(1, writes)
            assertTrue(dir.list().orEmpty().isEmpty())
        } finally { dir.deleteRecursively() }
    }

    @Test fun phoneAndTvHaveAnOfflineViewAndTheSharedPlayerHasAnExplicitSave() {
        fun source(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()
        for (name in listOf("ui/screens/DownloadsScreen", "ui/tv/TvDownloadsScreen")) {
            assertTrue(name, "OfflineHome(" in source(name))
            assertTrue(name, "OfflineDeleteAction(" in source(name))
        }
        assertTrue("openOfflinePlayback(" in source("ui/library/OfflineHome"))
        val offline = source("downloads/DownloadedPlayback").substringAfter("internal suspend fun openOfflinePlayback(")
            .substringBefore("private suspend fun openDownloadedPlaybackWithResume(")
        assertTrue("refreshSeasonBoundaryOnMount = false" in offline)
        assertTrue("rememberPlayerOfflineSave(" in source("player/PlayerScreen"))
        assertTrue("offlineSave" in source("player/PlayerChrome").substringAfter("ControlSheet.MORE -> {"))
        assertTrue("retainOfflineOwners(" in source("profile/ProfileStore"))
    }
}

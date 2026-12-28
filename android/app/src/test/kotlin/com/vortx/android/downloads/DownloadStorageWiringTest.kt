package com.vortx.android.downloads

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DownloadStorageWiringTest {
    @Test fun watchedCleanupHoldsExclusiveAdmissionThroughIndexCommitAndRequiresAnIntactCopy() {
        val store = source("downloads/DownloadStore")
        val watched = store.substringAfter("fun removeCompletedForWatchedReclaim").substringBefore("fun matchesManagedFileUri")
        assertTrue(watched.substringBefore("hydrationGate.withLock").contains("DownloadReaders.exclusive(record.id)"))
        assertTrue(watched.substringBefore("removeRecordLocked").contains("completedFileLocked(live)"))
        assertTrue(watched.contains("} ?: WatchedDownloadReclaimResult.NO_MATCHING_COMPLETED_DOWNLOAD"))
        val file = store.substringAfter("fun completedFileLocked").substringBefore("fun matchesCompletedMedia")
        for (check in listOf("managedFilesFor", "files.part", "files.tombstone", "RecoveryStaging.pending", "matchesCompletedMedia"))
            assertTrue(check, check in file)
    }

    private fun source(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()

    @Test fun unrestrictedPhoneAndTvKeepUndoReachableEvenAfterTheLastRemoval() {
        for (file in listOf("ui/screens/DownloadsScreen", "ui/tv/TvDownloadsScreen")) {
            val code = source(file)
            val open = code.indexOf("DownloadStorageButton(")
            assertTrue(file, open > 0 && open < code.indexOf("if (records.isEmpty())"))
            assertTrue(file, "DownloadRemovalButton(" in code)
            assertFalse(file, "DownloadManager.cancel(record.id)" in code)
        }
    }

    @Test fun undoDoesNotPromiseBytesForAnIndexOnlyEntry() {
        val code = source("ui/components/DownloadStorageDialog")
        assertTrue("R.string.disk_restore_entry_note" in code)
        assertTrue("R.string.disk_restored_entry" in code)
        assertTrue("it.witness == entry.witness" in code)
    }

    @Test fun removedPlayerCopiesReopenTheOriginalGrantAndRefreshAnAlreadyOpenDialog() {
        val visible = source("downloads/VisibleDownloads")
        assertTrue("removed.any { it.row.remoteURL == OfflineSource.MARKER }" in visible)
        assertTrue("create = false" in visible)
        val monitor = source("ui/components/DownloadStorageDialog").substringAfter("LaunchedEffect(selection)")
            .substringBefore("LaunchedEffect(access, refresh)")
        assertTrue("OfflineOwner.currentKey()" in monitor && "refresh++" in monitor)
        assertTrue("removeOfflineCopy(" in source("ui/library/OfflineHome"))
    }

    @Test fun staleQueueCancellationCannotEraseAFileThatJustFinished() {
        val cancel = source("downloads/DownloadManager").substringAfter("fun cancel(id: String)")
            .substringBefore("internal fun withWatchedReclaimAdmission")
        val lock = cancel.indexOf("synchronized(lock)")
        val completed = cancel.indexOf("DownloadState.COMPLETED")
        assertTrue(lock >= 0 && completed > lock && completed < cancel.indexOf("cancelWork(id)"))
    }

    @Test fun bothPublicAndPrivatePlaybackHoldTheFileUntilTheLastDecoderIsReleased() {
        val player = source("player/PlayerScreen")
        assertTrue("resourceReleaseGate.retainDownload(" in player)
        val release = source("data/DurableWatchReclaimCoordinator").substringAfter("private fun releaseIfReady()")
        assertTrue("downloadReaders" in release && release.indexOf("downloadReaders") < release.indexOf("releaseCallbacks"))
    }

    @Test fun aRestartPreservesRemovedCopiesWhileAStaleWorkerCannotSeeThem() {
        val code = source("downloads/DownloadStore")
        assertTrue("DownloadCaptions.prune(context.noBackupFilesDir, allIndexedRows())" in code)
        assertTrue("recordsByFilename = allIndexedRows()" in code)
        assertTrue("recoveryIndexReceipt(), allIndexedRows()" in code)
        assertTrue("DownloadReplacement.persistIndex(" in code)
    }

    @Test fun folderPickerIsForegroundOnlyAndNeverSavesOrInfersAPathFromAGrant() {
        val folder = source("downloads/DownloadFolder")
        val review = source("ui/components/DownloadStorageDialog")
        assertTrue("Intent.EXTRA_LOCAL_ONLY" in folder && "DocumentsContract.createDocument" in folder)
        assertTrue("Os.fstatvfs(" in folder && "Os.fsync(" in folder)
        assertTrue("Lifecycle.Event.ON_PAUSE" in review && "readyDownloadsAccess(" in review)
        assertFalse("takePersistableUriPermission" in folder || "rememberSaveable" in review)
        assertFalse("File(uri" in folder || "File(tree" in folder)
    }
}

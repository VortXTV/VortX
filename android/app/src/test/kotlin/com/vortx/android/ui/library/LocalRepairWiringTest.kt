package com.vortx.android.ui.library

import java.io.File
import org.junit.Assert.*
import org.junit.Test

class LocalRepairWiringTest {
    private fun source(name: String) = File("src/main/kotlin/com/vortx/android/ui/$name.kt").readText()

    @Test fun bothDownloadsSurfacesOpenTheSameAdultGatedTool() {
        assertTrue("OfflineHome(" in source("tv/TvDownloadsScreen"))
        assertTrue("OfflineHome(" in source("screens/DownloadsScreen"))
        assertTrue("LocalRepairButton(" in source("library/OfflineHome"))
        val session = source("library/LocalRepairSession")
        for (check in listOf("readyDownloadsAccess(", "storageOwnerCurrent(", "captureWatchNextMount(",
            "savedPosterUpdates(", "completedPlaybackFile(", ".peekMeta(", "detail.name != title.name", "mount.admit", "viewer.preferencePrefix"))
            assertTrue(check, check in session)
        val screen = source("library/LocalRepairDialog")
        for (check in listOf("SecureFlagPolicy.SecureOn", "requireDocumentPicker(", "isDocumentPicker()",
            "captureDownloadedSelection(", "ON_PAUSE", "focusRequester(", ".focusable()", "LiveRegionMode.Polite"))
            assertTrue(check, check in screen)
        for (forbidden in listOf("takePersistableUriPermission", "ACTION_OPEN_DOCUMENT_TREE", "listFiles(",
            "rememberSaveable", "privatePlay(", "openDownloadedPlayback(", "repository.meta(", "addToLibrary(", "setWatched(", "DownloadStore.upsert(",
            "DownloadManager.enqueue", "Log.", "openOutputStream("))
            assertFalse(forbidden, forbidden in screen || forbidden in session)
    }
}

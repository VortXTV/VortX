package com.vortx.android.ui.library

import java.io.File
import org.junit.Assert.*
import org.junit.Test

class TripWiringTest {
    private fun read(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()

    @Test fun everyAndroidSurfaceUsesTheSameTripPolicies() {
        assertTrue(read("ui/library/OfflineFinishPlanner").contains("TripPlannerButton("))
        for (path in listOf("ui/screens/DetailScreen", "ui/tv/TvDetailScreen")) {
            val host = read(path)
            assertTrue(path, host.contains("TripDetailButton("))
            assertTrue(path, host.contains("movieCollection"))
        }
        for (path in listOf("ui/screens/DownloadsScreen", "ui/tv/TvDownloadsScreen")) {
            assertTrue(path, read(path).contains("OfflineControls(planner"))
        }
    }

    @Test fun reviewDoesNotAutoplayResolveOrGrantTransfers() {
        val dialog = read("ui/library/TripDialogs")
        for (forbidden in listOf(".download(", ".resolve(", ".play(", "selectEpisode(", "WorkManager", ".resume(")) {
            assertFalse(forbidden, dialog.contains(forbidden))
        }
        assertTrue(dialog.contains(".showEpisodeSources("))
        assertTrue(dialog.contains("Lifecycle.State.RESUMED"))
        assertTrue(dialog.contains("NET_CAPABILITY_NOT_METERED"))
        assertTrue(dialog.contains("isActiveNetworkMetered"))
        assertTrue(dialog.contains("readyDownloadsAccess("))
        assertTrue(dialog.contains("TvAmbientBlocker()"))
    }

    @Test fun refreshRechecksFilesAndApplyUsesVerifiedReadySizes() {
        val dialog = read("ui/library/TripDialogs")
        assertTrue(dialog.contains("refreshEvidence = planner.retry"))
        assertTrue(dialog.contains("episode = selectedRow?.episode"))
        assertTrue(dialog.contains("planner.sizes"))
        assertTrue(dialog.contains("planner.applyTrip("))
        assertTrue(read("ui/library/OfflineFinishPlanner").contains("trip?.apply("))
    }

    @Test fun ownershipIsStampedOnlyAtManualSelectionAndPreferencesRetire() {
        val detail = read("ui/viewmodel/DetailViewModel")
        assertTrue(detail.contains("tripViewer = "))
        assertTrue(read("downloads/DownloadManager").contains("tripViewer = tripViewer"))
        val profile = read("profile/ProfileStore")
        assertTrue(profile.contains("forgetTripRules("))
        assertTrue(profile.substringAfter("retainTripRules(").substringBefore("retainCaptionLooks(")
            .contains("keychainAccount(it), activeUsesEngineHistory)"))
        val core = read("ui/library/TripQueue")
        assertFalse(core.contains("SharedPreferences"))
    }
}

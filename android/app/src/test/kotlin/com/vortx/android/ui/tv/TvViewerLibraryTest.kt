package com.vortx.android.ui.tv

import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class TvViewerLibraryTest {
    private fun source(file: String) = listOf("", "app/", "android/app/")
        .map { File("${it}src/main/kotlin/com/vortx/android/$file.kt") }
        .first(File::isFile).readText()

    @Test fun seriesActionHasAnExplicitReviewAndAnOwnerCheckedUndo() {
        assertTrue("series action is reachable", "TvSeriesWatchAction(" in source("ui/tv/TvDetailScreen"))
        val action = source("ui/tv/TvSeriesWatchAction")
        assertTrue("inspectTvSeries(" in action && "applyTvSeries(" in action && "tv_series_undo" in action)
        val repo = source("engine/NativeCatalogRepository")
        assertTrue("tvPlan?.verifyCandidate(" in repo && "tvPlan?.requireCurrent(" in repo)
    }

    @Test fun libraryRestoresAnAttachedCardAfterReturnRemovalAndWatchedChanges() {
        val library = source("ui/tv/TvLibraryScreen")
        assertTrue("return focus", "rememberTvCard(" in library)
        assertTrue("gridState.scrollToItem(" in library && "requestFocus()" in library)
        assertTrue("onRemove = { rememberTvCard(" in library && "onMarkWatched = { isWatched -> rememberTvCard(" in library)
    }

    @Test fun shortcutOnlyEntersTheExistingPinChallengeFromColdStart() {
        val picker = source("ui/tv/TvWhosWatchingScreen")
        assertTrue("opt in", "TvPinPromptSetting(" in source("ui/tv/TvSettingsScreen"))
        assertTrue("allowShortcut = !manualPicker" in source("ui/tv/TvApp"))
        val app = source("ui/tv/TvApp")
        assertTrue("signed-out gate before shell", "|| protectSignedOut" in app &&
            app.indexOf("rememberSignedOutTvPrivacy(") < app.indexOf("TvShell("))
        assertTrue("keep the pending handoff mounted", "remember(roster.mount, roster.account)" in source("ui/tv/TvPinPrompt"))
        assertTrue("privatePrompt = true" in picker && "profile.pinMatches(input)" in picker)
        val shortcut = picker.substringAfter("if (shortcut != null)").substringBefore("val lifecycleActive")
        assertTrue("TvWhosWatchingPinGate(" in shortcut && "return" in shortcut && "Backdrop" !in shortcut)
    }
}

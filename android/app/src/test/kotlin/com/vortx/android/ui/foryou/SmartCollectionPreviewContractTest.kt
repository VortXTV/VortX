package com.vortx.android.ui.foryou

import java.io.File
import org.junit.Assert.*
import org.junit.Test

class SmartCollectionPreviewContractTest {
    private fun source(file: String) = listOf("", "app/", "android/app/")
        .map { File("${it}src/main/kotlin/com/vortx/android/ui/$file.kt") }
        .first(File::isFile).readText()

    @Test fun draftOnlyRequestsUncachedTitlesFromThePreviewAction() {
        val editor = source("foryou/ForYouPickers").substringAfter("fun SmartCollectionEditor(")
        assertFalse("no second discovery on chip edit", "ForYouRowsModel.titles(" in editor)
        assertTrue("R.string.smart_preview_action" in editor && "collections.requestPreview(" in editor)
        assertTrue("R.string.smart_preview_pool" in editor)
        assertTrue("prepare(opening, collection)" in editor && "prepareDelete(opening, existing)" in editor)
    }

    @Test fun bothEditorsShareTheDisplayedRowAndRetireWithTheViewer() {
        for (file in listOf("screens/SmartCollectionsScreen", "tv/TvSmartCollectionsScreen")) {
            val screen = source(file)
            assertTrue(file, "collections = state" in screen && "remember(state.viewer)" in screen)
            assertTrue(file, "state.row(collection.rules)" in screen && "state.isCurrent()" in screen)
        }
        assertTrue("readOnly = true" in source("screens/SmartCollectionsScreen"))
    }

    @Test fun replacingAViewerResetsTheFlowAndSavingCannotRestartAPendingPreview() {
        val state = source("foryou/SmartCollectionsState")
        assertTrue("key(catalogue) { catalogue.data.collectAsStateWithLifecycle()" in state)
        val editor = source("foryou/ForYouPickers").substringAfter("fun SmartCollectionEditor(")
        assertTrue("val previewPending = requested &&" in editor)
        assertTrue("if (!previewPending) chip(stringResource(R.string.for_you_save)" in editor)
    }

    @Test fun savedRequestsSurviveRenamingOrEditingAnotherCollection() {
        val state = source("foryou/SmartCollectionsState")
        assertFalse("LaunchedEffect(catalogue, admitted.collections)" in state)
        assertTrue("catalogue.savedQueries(admitted.collections)" in state)
        assertTrue("key(catalogue, query)" in state && "catalogue.load(collection.rules)" in state)
    }

    @Test fun homeUsesTheSameProfileHistoryForPinnedRowsAfterOwnershipIsChecked() {
        val home = source("viewmodel/CatalogViewModels")
        val refresh = home.substringAfter("private fun refreshPersonalizedRails()").substringBefore("val topPicksWork")
        assertTrue("library.filter { it.watched }" !in refresh)
        assertTrue(refresh.indexOf("if (!requestIsCurrent())") in 0 until refresh.indexOf("forYouOwned ="))
        val pins = home.substringAfter("private fun refreshForYou()").substringBefore("private fun currentContinueWatchingPermit()")
        assertTrue("it.home && it.rules.hideWatched" in pins && "repo.playbackHistorySnapshot(" in pins)
        assertTrue("coroutineContext.ensureActive()" in pins && "renderedOwner ==" in pins)
    }

    @Test fun watchesAreObservedFromActualPlaybackRatherThanSavedMembership() {
        val state = source("foryou/SmartCollectionsState")
        assertTrue("repository.ctxUpdates()" in state && "playbackHistorySnapshot(" in state)
        assertFalse("repository.library()" in state)
        assertTrue("needsPicker" in state && "isKids" in state)
    }
}

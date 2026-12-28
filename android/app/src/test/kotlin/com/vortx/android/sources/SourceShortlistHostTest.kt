package com.vortx.android.sources

import java.io.File
import org.junit.Assert.*
import org.junit.Test

class SourceShortlistHostTest {
    private fun file(path: String) = listOf("", "app/", "android/app/")
        .map { File("${it}src/main/$path") }.first(File::isFile).readText()
    private fun source(file: String) = file("kotlin/com/vortx/android/$file.kt")

    @Test fun phoneTabletAndRemoteShareTheManualEntryAndFilteredRows() {
        for (screen in listOf(source("ui/screens/DetailScreen"), source("ui/tv/TvSourceList"))) {
            assertTrue(screen.contains("SourceShortlistButton("))
            assertTrue(screen.contains("groups = facetGroups"))
            assertTrue(screen.contains("onManual = onLibraryCheck"))
        }
        for (screen in listOf(source("ui/screens/DetailScreen"), source("ui/tv/TvDetailScreen"))) {
            assertTrue(screen.contains("onShortlistPlay = { pick ->"))
            assertTrue(screen.contains("viewModel.playShortlisted(pick)"))
        }
    }

    @Test fun manualAdmissionRetainsThePublicationAndNeverFallsBackToAPeer() {
        val vm = source("ui/viewmodel/DetailViewModel")
        val body = vm.substringAfter("internal fun playShortlisted(").substringBefore("private fun play(")
        assertTrue(body.contains("manualPick = true"))
        assertTrue(body.contains("preparedAdmission = "))
        assertTrue(body.contains("visiblePlayerGroups()"))
        val access = vm.substringAfter("internal fun shortlistAdmission(").substringBefore("internal fun playShortlisted(")
        assertTrue(access.contains("evidence.forOwner("))
        assertTrue(access.contains("sourceObservations.changes.value =="))
        assertTrue(access.contains("evidence.request === request"))
        assertTrue(access.contains("plan.service("))
        assertTrue(body.contains("retireAutomaticSourcePick()") || vm.contains("if (manualPick) retireAutomaticSourcePick()"))
        assertTrue(vm.contains("manualPick && preparedAdmission != null"))
        assertTrue(vm.contains("withBingeTransport(instantOnly)"))
        assertTrue(vm.contains("instantOnly && playable.isTorrent"))
        val controls = source("ui/components/SourceShortlistButton")
        assertTrue(controls.contains("BadgePanel("))
        assertTrue(controls.contains("focusRequester("))
        assertTrue(controls.contains("Lifecycle.Event.ON_STOP"))
        assertTrue(controls.contains("withContext(Dispatchers.Default)"))
        assertTrue(controls.contains("ensureActive()"))
        assertTrue(controls.contains("rememberUpdatedState("))
        assertTrue(controls.contains("onPlay("))
        assertTrue(controls.contains("guide.permitsShortlist("))
        assertTrue(controls.contains("SourceFactBadges("))
        assertFalse(controls.contains("priority++"))
        val policy = source("sources/SourceShortlist")
        for (word in listOf("cacheCheck(", ".resolve(", "warmFromGroups(", "openConnection(", "playableUrl(",
            ".download(", "StreamRanking.isCachedSource(", ".runtimeSeconds")) {
            assertFalse(word, controls.contains(word) || policy.contains(word))
        }
    }

    @Test fun localViewerSettingsRemainOutsideBothBackupsAndExpireWithProfile() {
        val settings = source("ui/components/SourceShortlistButton")
        assertTrue(settings.contains("TrackViewer.current("))
        assertTrue(settings.contains("captionFile("))
        assertTrue(settings.contains("retainedBy("))
        assertTrue(source("profile/ProfileStore").contains("forgetSourceShortlist("))
        val excluded = Regex("vortx_caption_looks.xml")
        assertEquals(1, excluded.findAll(file("res/xml/backup_rules.xml")).count())
        assertEquals(2, excluded.findAll(file("res/xml/data_extraction_rules.xml")).count())
    }
}

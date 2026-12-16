package com.vortx.android.engine

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class VortxRankingPublicationTest {
    @Test fun comparisonIsOptInAtTheAcceptedDetailPublication() {
        assertEquals("sourceOrderComparison", VortxRankingShadow.FLAG_KEY)
        assertEquals("sourceGradeComparison", VortxRankingShadow.GRADE_KEY)
        val root = File("src/main/kotlin/com/vortx/android")
        val vm = File(root, "ui/viewmodel/DetailViewModel.kt").readText()
        val producer = File(root, "engine/SourceListModel.kt").readText()
        assertTrue(producer.contains("VortxRankingShadow.capture(it, assembled.groups"))
        assertTrue(!producer.contains("takeIf(VortxRankingShadow::bounded)"))
        val load = vm.substringAfter("private fun startSourceLoad(").substringBefore("private fun episodeBudget(")
        assertTrue(load.contains("comparisonAccess = currentComparisonAccess(token)"))
        assertTrue(load.contains("VortxRankingShadow.shared.mode()"))
        assertTrue(vm.contains("comparisonType = type"))
        assertEquals(1, vm.split("comparisonAccess = currentComparisonAccess(").size - 1)
        val detail = vm.substringAfter("sourceModel.state.collect { st ->").substringBefore("ProfileStore.sharedOrNull()")
        val display = detail.indexOf("_streams.value = UiState.Success(visible)")
        val comparison = detail.indexOf("sourceModel.comparePublishedOrder(st)")
        assertTrue(display >= 0 && comparison > display)
        val guard = detail.substring(comparison)
        assertTrue(guard.contains("sourceRequestFence.accepts(token, sourceSticky.currentProfileId())"))
        assertTrue(guard.contains("isRouteAdmissionCurrent()"))
        assertTrue(guard.contains("sourcePublicationBridge.visibleGroups(token, st.groups) === st.groups"))
        assertTrue(guard.contains("_streams.value === shown"))
        assertTrue(detail.contains("access.first == token.generation"))
        assertTrue(guard.contains("currentComparisonAccess(token) === access.second"))
        assertTrue(guard.contains("VortxRankingShadow.shared.mode() == access.third"))
    }
}

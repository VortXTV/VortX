package com.vortx.android.ui

import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.iptv.LiveLockRules
import com.vortx.android.model.InstalledAddon
import com.vortx.android.ui.components.LiveSourceLocks
import java.io.File
import org.junit.Assert.*
import org.junit.Test

class AddonDisplayWiringTest {
    @Test fun searchEditionKeepsTheValidatedRenderingOnTouchAndTv() {
        val poster = ui("components/Poster")
        assertTrue("editionLabel = edition.takeIf" in poster)
        assertTrue("item.name.displayLabel()" in poster)
        assertTrue("editionLabel ?: subtitle?.displayLabel()" in ui("components/PosterCard"))
        val tv = ui("tv/TvComponents")
        assertTrue("val subtitle = edition ?: (item.caption" in tv)
        assertFalse("text = subtitle.displayLabel()" in tv)
    }

    private fun ui(file: String): String {
        val relative = "src/main/kotlin/com/vortx/android/ui/$file.kt"
        return listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
            .first(File::isFile).readText()
    }

    @Test fun bothInstallersAndSettingsDisplayNamesButKeepOriginalActions() {
        for (surface in listOf("screens/AddonStoreScreen", "tv/TvAddonExtras")) {
            val body = ui(surface)
            assertTrue(surface, "safeAddonName(addon.name, addon.transportUrl)" in body)
            assertTrue(surface, "addon.summary.displayLabel(multiline = true)" in body)
            assertTrue(surface, "viewModel.install(addon, viewer)" in body)
            assertFalse(surface, "key = { it.transportUrl }" in body)
        }
        for (surface in listOf("screens/AddonsScreen", "tv/TvAddonsScreen")) {
            val body = ui(surface)
            assertTrue(surface, "safeAddonName(addon.name, addon.transportUrl)" in body)
            assertTrue(surface, "safeAddonHost(addon.transportUrl)" in body)
            assertTrue(surface, "viewModel.toggleAddon(addon, viewer)" in body)
            assertTrue(surface, "heading()" in body)
            assertTrue(surface, "viewModel.routeManagement.value === rendered" in body)
            assertTrue(surface, "locks.withConfiguration(rendered, addon" in body)
            assertTrue(surface, "viewModel.accountReadiness.value == AddonAccountReadiness.Ready" in body)
            assertTrue(surface, "viewModel.state.value is UiState.Success" in body)
        }
        assertTrue("R.string.addon_action_named" in ui("screens/AddonsScreen"))
        assertTrue("R.string.addon_configuration_qr" in ui("tv/TvAddonExtras"))
        assertTrue("label = { Text(stringResource(R.string.addon_manifest_label)" in ui("screens/AddonsScreen"))
        assertTrue("label = { Text(stringResource(R.string.addon_search_label)" in ui("screens/AddonStoreScreen"))
    }

    @Test fun configurationRequiresTheOriginalRowAndBothRevisionsBeforeRedraw() {
        val row = InstalledAddon("https://synthetic.invalid/manifest.json", "Synthetic",
            isConfigurable = true, rawDescriptorJson = """{"manifest":{"types":["tv"]}}""")
        var nativeCurrent = true
        var lockCurrent = true
        var publishing = false
        var opened = 0
        val snapshot = AddonManagementSnapshot(listOf(row)) { action ->
            if (!nativeCurrent) false else {
                publishing = true
                try { action(); true } finally { publishing = false }
            }
        }
        val locks = LiveSourceLocks(LiveLockRules()) {
            assertTrue(publishing)
            lockCurrent
        }
        fun press(addon: InstalledAddon = row) = locks.withConfiguration(snapshot, addon) {
            assertTrue(publishing)
            opened++
            true
        }
        assertTrue(press())
        assertFalse(press(row.copy()))
        assertFalse(locks.withConfiguration(snapshot, row) { false })
        val protected = LiveSourceLocks(LiveLockRules(settings = true)) { true }
        assertFalse(protected.withConfiguration(snapshot, row) { opened++; true })
        lockCurrent = false
        assertFalse(press())
        lockCurrent = true
        nativeCurrent = false
        assertFalse(press())
        assertEquals(1, opened)
    }

    @Test fun tvConfigurationRetiresWithTheRenderedSnapshotAndSavedLocks() {
        val tv = ui("tv/TvAddonsScreen")
        assertTrue("remember(viewer, rendered, locks)" in tv)
        assertTrue("configure(addon) { configureAddon = addon" in tv)
        assertTrue("configureAddon?.takeIf { configure(it)" in tv)
        assertTrue("configureAddon === addon && configure(addon, open)" in tv)
        assertTrue("withConfiguration { openAddonPage(context, url) }" in ui("tv/TvAddonExtras"))
        assertTrue("app.liveLocks.read(owner.accountSlot) === snapshot" in ui("components/LiveLockControls"))
    }

    @Test fun pairingNeverPrintsThePageOrManifestAndRevalidatesOnPress() {
        val body = ui("screens/AddonPairingScreen")
        assertFalse(Regex("""Text\(\s*(?:pageUrl|item\.url|item\.label)\s*,""").containsMatchIn(body))
        val owner = ui("viewmodel/AddonPairingViewModel")
        assertTrue("host = safeAddonHost(delivery.url)" in owner)
        assertFalse("url = delivery.url" in owner)
        assertTrue("viewer.value === expected" in owner)
        assertTrue("state.value as? UiState.Active" in owner)
        assertTrue("isPairingPage(session.pageUrl, session.token)" in owner)
        assertTrue("pairingExpired(" in owner)
        assertTrue("viewModel.ownsPage(viewer, page)" in body)
        assertTrue("onOpenPage" in body)
        assertTrue("isPairingPage(" in body)
        assertTrue("tv = true" in ui("tv/TvAddonExtras"))
    }

    @Test fun rtlUsesLogicalRowsAndMirrorsTheHeroContrast() {
        val header = ui("../player/PlayerChrome")
        assertTrue("end = header.firstOrNull()" in header)
        assertTrue("this.start = it" in header && "this.end = it" in header)
        val drawer = ui("../player/PlayerBrowser")
        assertTrue("LocalLayoutDirection.current == LayoutDirection.Rtl" in drawer)
        assertTrue("rows.move(focus, x, y, activeId, remembered, rtl = rtl)" in drawer)
        for (file in listOf("screens/DetailScreen", "tv/TvDetailScreen", "tv/TvAmbientHero")) {
            assertTrue(file, "leadingScrim(" in ui(file))
        }
    }

    @Test fun metadataUsesDisplayFieldsWithoutRewritingRequests() {
        for ((file, value) in mapOf(
            "components/PosterCard" to "title", "components/Poster" to "text",
            "screens/DetailScreen" to "m.name", "tv/TvDetailScreen" to "detail.name",
            "tv/TvCinemaCards" to "item.name", "screens/HomeScreen" to "item.name",
            "tv/TvAmbientHero" to "item.name", "tv/TvSourceList" to "source.addon",
            "components/CinemaEpisodeCard" to "title", "components/EpisodeRow" to "title",
            "screens/CustomizeHomeScreen" to "entry.addonName", "tv/TvCustomizeHomeScreen" to "entry.addonName",
        )) assertTrue(file, "$value.displayLabel(" in ui(file))
        assertTrue("onSelect(option.requestJson)" in ui("screens/OtherScreens"))
        assertTrue("onSelect(it.value)" in ui("tv/TvDiscoverScreen"))
        assertFalse("displayLabel" in ui("components/EpisodeNavigation"))
        assertFalse("displayLabel" in ui("viewmodel/AddonStoreViewModel"))
    }
}

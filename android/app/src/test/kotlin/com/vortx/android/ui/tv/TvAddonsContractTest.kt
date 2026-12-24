package com.vortx.android.ui.tv

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TvAddonsContractTest {
    @Test
    fun `TV add-on move policy swaps adjacent URLs and keeps focus enabled`() {
        assertEquals(
            TvAddonMoveResult(listOf("b", "a", "c"), TvAddonMoveDirection.DOWN),
            tvAddonMove(listOf("a", "b", "c"), "b", TvAddonMoveDirection.UP),
        )
        assertEquals(
            TvAddonMoveResult(listOf("a", "c", "b"), TvAddonMoveDirection.UP),
            tvAddonMove(listOf("a", "b", "c"), "b", TvAddonMoveDirection.DOWN),
        )
    }

    @Test
    fun `TV add-on move policy rejects bounds and stale removed rows while using current membership`() {
        assertEquals(null, tvAddonMove(listOf("a", "b"), "a", TvAddonMoveDirection.UP))
        assertEquals(null, tvAddonMove(listOf("a", "b"), "b", TvAddonMoveDirection.DOWN))
        assertEquals(null, tvAddonMove(listOf("a", "c"), "b", TvAddonMoveDirection.UP))
        assertEquals(
            TvAddonMoveResult(listOf("a", "b", "c"), TvAddonMoveDirection.UP),
            tvAddonMove(listOf("a", "c", "b"), "b", TvAddonMoveDirection.UP),
        )
    }

    @Test
    fun `TV move controls use the shared reorder path and keep manifest links out of focus keys`() {
        val addons = readProjectFile("src/main/kotlin/com/vortx/android/ui/tv/TvAddonsScreen.kt")
        assertTrue(addons.contains("latestInstalled.map(InstalledAddon::transportUrl)"))
        assertTrue(addons.contains("tvAddonMove(latestUrls, transportUrl, direction)"))
        assertTrue(addons.contains("viewModel.applyOrder(result.order, viewer, latestManagement)"))
        val phone = readProjectFile("src/main/kotlin/com/vortx/android/ui/screens/AddonsScreen.kt")
        assertTrue(phone.contains("key(rendered)"))
        assertTrue(phone.contains("viewModel.applyOrder(it, viewer, rendered)"))
        assertTrue(addons.contains("key = InstalledAddon::presentationKey"))
        assertTrue(addons.contains("moveFocus?.presentationKey == addon.presentationKey"))
        assertTrue(addons.contains("FocusRequester()"))
        assertTrue(addons.contains("enabled = canMoveUp"))
        assertTrue(addons.contains("enabled = canMoveDown"))
    }

    @Test
    fun `shared viewers keep personal controls and never see Main editing or retained store install actions`() {
        fun ui(file: String) = readProjectFile("src/main/kotlin/com/vortx/android/ui/$file.kt")
        val phone = ui("screens/AddonsScreen")
        val tv = ui("tv/TvAddonsScreen")
        for (body in listOf(phone, tv)) {
            assertTrue(body.contains("viewer?.canEdit == true"))
            assertTrue(body.contains("R.string.addon_shared_profile"))
            assertTrue(body.contains("viewModel.toggleAddon(addon, viewer)"))
            assertTrue(body.contains("if (canEdit"))
            assertTrue(body.contains("viewModel::recheckHealth"))
        }
        assertTrue(phone.contains("if (canEdit && !addon.isProtected && !addon.isOfficial)"))
        assertTrue(phone.contains("if (canEdit && !addon.isProtected)"))
        assertTrue(phone.contains("if (canEdit && addon.isConfigurable)"))
        assertTrue(tv.contains("onConfigure = if (canEdit && addon.isConfigurable)"))
        for (body in listOf(ui("screens/AddonStoreScreen"), ui("tv/TvAddonExtras"))) {
            assertTrue(body.contains("viewer?.canEdit == true"))
            assertTrue(body.contains("viewModel.install(addon, viewer)"))
        }
        assertTrue(ui("screens/AddonPairingScreen").contains("viewModel.stop("))
        assertTrue(ui("screens/ImportScreens").contains("viewer.repo.installAddon(url)"))
    }

    @Test
    fun `TV settings routes to add-ons and Back restores the settings target`() {
        assertEquals(TvSettingsRoute.ROOT, TvSettingsRoute.ADDONS.back())
        assertEquals(TvAddonsFocusTarget.BACK, tvAddonsFocusTarget(TvAddonsFocusEvent.SCREEN_ENTRY))
        assertEquals(
            TvAddonsFocusTarget.SETTINGS_ADDONS,
            tvAddonsFocusTarget(TvAddonsFocusEvent.BACK_TO_SETTINGS),
        )
    }

    @Test
    fun `TV route passes one shared AddonsViewModel into the add-ons surface`() {
        val shell = readProjectFile("src/main/kotlin/com/vortx/android/ui/tv/TvShell.kt")
        val addons = readProjectFile("src/main/kotlin/com/vortx/android/ui/tv/TvAddonsScreen.kt")

        // The add-ons surface moved from the settings screen to the TV shell; the CONTRACT is unchanged:
        // ONE shared AddonsViewModel instance handed to the screen, health collected live off it.
        assertTrue(shell.contains("TvSettingsScreen(repo = repo"))
        assertTrue(shell.contains("val addonsVm: AddonsViewModel = viewModel("))
        assertTrue(shell.contains("TvAddonsScreen(") && shell.contains("viewModel = addonsVm"))
        assertTrue(addons.contains("val health by viewModel.health.collectAsStateWithLifecycle()"))
        assertFalse(addons.contains("AddonHealthStore()"))
    }

    @Test
    fun `phone and TV screen entry invoke the shared non-forced refresh hook`() {
        val phone = readProjectFile("src/main/kotlin/com/vortx/android/ui/screens/AddonsScreen.kt")
        val tv = readProjectFile("src/main/kotlin/com/vortx/android/ui/tv/TvAddonsScreen.kt")

        assertTrue(phone.contains("LaunchedEffect(viewModel)"))
        assertTrue(phone.contains("viewModel.onScreenEntry()"))
        assertTrue(tv.contains("LaunchedEffect(viewModel)"))
        assertTrue(tv.contains("viewModel.onScreenEntry()"))
    }

    @Test
    fun `TV add-ons rows badges and re-check action are D-pad focusable`() {
        val addons = readProjectFile("src/main/kotlin/com/vortx/android/ui/tv/TvAddonsScreen.kt")
        val settings = readProjectFile("src/main/kotlin/com/vortx/android/ui/tv/TvSettingsScreen.kt")

        assertTrue(addonsFocusContract(addons, settings))

        val mutations = listOf(
            addons.replace("focusRequester = backFocus", "focusRequester = null") to settings,
            addons.replace("backFocus.requestFocus()", "false") to settings,
            addons.replace("onClick = viewModel::recheckHealth", "onClick = {}") to settings,
            addons.replace("AddonHealthIndicator(health)", "Text(health.label)") to settings,
            addons to settings.replace("focusRequester = addonsFocus", "focusRequester = null"),
            addons to settings.replace("addonsFocus.requestFocus()", "false"),
        )
        mutations.forEachIndexed { index, (mutatedAddons, mutatedSettings) ->
            assertFalse(
                "TV add-ons focus mutation $index survived",
                addonsFocusContract(mutatedAddons, mutatedSettings),
            )
        }
    }

    @Test
    fun `new phone and TV add-on health copy is resource backed`() {
        val phone = readProjectFile("src/main/kotlin/com/vortx/android/ui/screens/AddonsScreen.kt")
        val tv = readProjectFile("src/main/kotlin/com/vortx/android/ui/tv/TvAddonsScreen.kt")
        val settings = readProjectFile("src/main/kotlin/com/vortx/android/ui/tv/TvSettingsScreen.kt")
        val resources = readProjectFile("src/main/res/values/strings.xml")

        val ids = listOf(
            "addons_title",
            "addon_health_not_checked",
            "addon_health_checking",
            "addon_health_online_ms",
            "addon_health_slow_ms",
            "addon_health_unreachable",
            "addon_health_recheck",
            "addon_health_tv_description",
            "addon_health_loading",
            "addon_health_empty",
            "addon_health_try_again",
            "addon_health_managed",
            "addon_health_turn_on",
            "addon_health_turn_off",
            "addon_health_tv_navigation_description",
        )
        ids.forEach { id ->
            assertTrue("missing string resource $id", resources.contains("name=\"$id\""))
        }
        assertTrue(phone.contains("stringResource(R.string.addon_health_recheck)"))
        assertTrue(phone.contains("stringResource(R.string.addon_health_online_ms"))
        assertTrue(tv.contains("stringResource(R.string.addon_health_tv_description)"))
        assertTrue(tv.contains("stringResource(R.string.addon_health_recheck)"))
        assertTrue(settings.contains("stringResource(R.string.addons_title)"))
        assertFalse(tv.contains("\"Re-check status\""))
        assertFalse(tv.contains("\"Loading your add-ons...\""))
        assertFalse(tv.contains("\"No add-ons installed.\""))
    }

    private fun addonsFocusContract(addons: String, settings: String): Boolean =
        addons.contains("focusRequester = backFocus") &&
            addons.contains("backFocus.requestFocus()") &&
            addons.contains("onClick = viewModel::recheckHealth") &&
            addons.contains("AddonHealthIndicator(health)") &&
            addons.contains("TvAddonRow(") &&
            addons.contains("Surface(") &&
            settings.contains("focusRequester = addonsFocus") &&
            settings.contains("addonsFocus.requestFocus()")

    private fun readProjectFile(relativePath: String): String {
        val candidates = listOf(File(relativePath), File("app/$relativePath"), File("android/app/$relativePath"))
        return candidates.firstOrNull(File::isFile)?.readText()
            ?: error("Could not locate $relativePath from ${File(".").absolutePath}")
    }
}

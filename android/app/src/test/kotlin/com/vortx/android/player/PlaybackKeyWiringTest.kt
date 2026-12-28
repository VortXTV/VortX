package com.vortx.android.player

import java.io.File
import org.junit.Assert.*
import org.junit.Test

class PlaybackKeyWiringTest {
    private fun source(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()

    @Test fun theSharedPhoneTabletAndTvPlayerRoutesOnlyOverridesBeforeItsExistingHandlers() {
        val screen = source("player/PlayerScreen")
        val preview = screen.substringAfter("videoModifier = Modifier").substringAfter(".onPreviewKeyEvent {")
            .substringBefore(".onKeyEvent {")
        val route = preview.indexOf("playbackKeys.key(native)")
        assertTrue(route in 0 until preview.indexOf("gamepad.key(native)"))
        assertTrue(route < preview.indexOf("playerKeyboardShortcut("))
        val scope = screen.substringAfter("BindPlaybackKeys(").substringBefore("val touchGuard")
        for (guard in listOf("!sidebarFocused", "!keyboardOverlayOpen()", "!controlsLocked", "!pip.isInPip",
            "evidenceActive()", "!showStartupCover", "playbackSessionKey", "sourceSwitchState.revision",
            "privateSession == null", "performKeyboardShortcut(", "performControllerAction(", "userEdgeSeek(")) {
            assertTrue(guard, guard in scope)
        }
        assertTrue("controlStore = controlStore" in screen)
        assertTrue("PlaybackKeyEditor(" in source("player/PlayerChrome"))
    }

    @Test fun systemBackAndRawNavigationBothRetireHoldsWithoutClaimingNavigation() {
        val screen = source("player/PlayerScreen")
        val back = screen.substringAfter("BackHandler(enabled = isTvPlayer && !playerExitRequested)")
            .substringBefore("LaunchedEffect(controlsVisible, overlayOpen)")
        assertTrue("playbackKeys.cancel()" in back)
        val input = source("player/PlaybackKeyInput")
        assertTrue("presses.navigationDown(event.keyCode)" in input)
    }

    @Test fun dismissingAnAdvisoryCancelsHeldShortcutsForRawAndSystemBack() {
        val screen = source("player/PlayerScreen")
        val consumed = screen.substringAfter("advisories.key(native)").substringBefore("return@onPreviewKeyEvent true")
        assertTrue("playbackKeys.cancel()" in consumed)
        val banner = screen.substringAfter("advisories.Banner(").substringBefore("modifier = Modifier")
        assertTrue("cancelShortcuts = playbackKeys::cancel" in banner)
        val notice = source("advisories/PlayerAdvisories")
        assertTrue("val dismissNotice = { cancelShortcuts(); panel = null }" in notice)
        assertTrue("BackHandler(enabled = !skipOwnsBack, onBack = dismissNotice)" in notice)
        assertTrue("dismiss = dismissNotice" in notice)
    }

    @Test fun inPlayerKeysIndicateWhichAssignmentsAreUnavailableForThisVideo() {
        val screen = source("player/PlayerScreen")
        val chrome = source("player/PlayerChrome")
        val editor = source("player/PlaybackKeyEditor")
        assertTrue("ControlSheet.KEYBOARD_SHORTCUTS) gamepadContext()" in screen)
        assertTrue("playback = shortcutContext, onDismiss = stepBack" in chrome)
        assertTrue(".playerSheetBackKeys(Triple(group, active, hold), ::back)" in editor)
        assertTrue("playback.hintLabel(action) == null" in editor)
        assertTrue("R.string.player_controls_unavailable" in editor)
    }

    @Test fun bothSettingsHostsAndTvSearchExposeTheSameProfileEditor() {
        for (host in listOf("ui/screens/PlaybackSettingsScreen", "ui/tv/TvSettingsScreen")) {
            val source = source(host)
            assertTrue("PlaybackKeyEditor(" in source && "remember(controlStore)" in source)
            assertTrue("R.string.playback_keys_title" in source)
        }
        assertTrue("R.string.playback_keys_search" in source("ui/tv/TvSettingsScreen"))
    }

    @Test fun bothOptedInActivityHostsObserveAxesWithoutStealingStickNavigation() {
        for (host in listOf("MainActivity", "ui/tv/TvActivity")) {
            val code = source(host)
            assertTrue(host, "playerGamepadMotion?.invoke(event)" in code)
            assertTrue(host, "return super.dispatchGenericMotionEvent(event)" in code)
        }
        val input = source("player/PlayerGamepadInput")
        assertTrue("is TvActivity" in input && "is MainActivity" in input)
    }

    @Test fun controllerFamilyIsCapturedEvenWhenTheCustomRouteConsumesTheEvent() {
        val screen = source("player/PlayerScreen").substringAfter("videoModifier = Modifier")
        assertTrue(screen.indexOf("gamepad.observeFamily(native)") in 0 until screen.indexOf("playbackKeys.key(native)"))
        val input = source("player/PlayerGamepadInput")
        assertTrue("activity !is TvActivity ||" in input && "acceptsPlaybackKeys()" in input)
    }

    @Test fun englishAndRussianHaveTheSameEditorStringsAndFormattingArguments() {
        fun read(locale: String): Map<String, List<String>> {
            val file = File("src/main/res/$locale/strings_playback_keys.xml")
            assertTrue(file.isFile)
            val rows = javax.xml.parsers.DocumentBuilderFactory.newInstance().newDocumentBuilder()
                .parse(file).getElementsByTagName("string")
            return (0 until rows.length).associate { i ->
                val entry = rows.item(i)
                assertTrue(entry.textContent.isNotBlank())
                entry.attributes.getNamedItem("name").nodeValue to
                    Regex("""%\d+\$[sd]""").findAll(entry.textContent).map { it.value }.sorted().toList()
            }
        }
        assertEquals(read("values"), read("values-ru"))
    }
}

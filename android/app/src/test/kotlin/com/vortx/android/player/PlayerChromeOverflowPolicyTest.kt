package com.vortx.android.player

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class PlayerChromeOverflowPolicyTest {
    @Test
    fun `the toolbar is bounded independently of width and More is outside the editable list`() {
        val chrome = source("src/main/kotlin/com/vortx/android/player/PlayerChrome.kt")
        val header = chrome.substringAfter("if (showTransport) Column(", missingDelimiterValue = "").substringBefore("Row(horizontalArrangement")
        assertEquals(3, PlayerControlLayout.LIMIT)
        assertTrue("header.firstOrNull()?.let(shortcutFocus::getValue) ?: tvMoreFocus" in header)
        assertTrue("header.lastOrNull()?.let(shortcutFocus::getValue) ?: tvChromeFocus" in header)
        assertTrue("header.getOrNull(index - 1)?.let(shortcutFocus::getValue) ?: tvChromeFocus" in header)
        assertTrue("header.getOrNull(index + 1)?.let(shortcutFocus::getValue) ?: tvMoreFocus" in header)
        assertTrue("openSheetFromControl(ControlSheet.MORE, tvMoreFocus)" in header)
    }

    @Test
    fun `conditional sheets retain their gates and host controls remain in More`() {
        val chrome = source("src/main/kotlin/com/vortx/android/player/PlayerChrome.kt")
        val availability = chrome.substringAfter("fun available(action: PlayerShortcut)").substringBefore("val layout by controlStore.layout")
        assertTrue("qualityOptions?.isInitialized() == true" in availability && "qualityChoices.size > 1" in availability)
        assertTrue("episodeChoices.size > 1 || failedEpisode != null || episodeSwitchPending" in availability)
        assertTrue("PlayerShortcut.CHAPTERS -> chapters.isNotEmpty()" in availability)
        assertTrue("PlayerShortcut.SHARE -> PlayerHandoff.canRouteExternally(playable)" in availability)
        assertTrue("layout.toolbar(::available)" in chrome)
        val more = chrome.substringAfter("ControlSheet.MORE ->").substringBefore("ControlSheet.EDIT_CONTROLS ->")
        assertTrue("layout.more(::available)" in more)
        for (host in listOf("onShowQueue?.let", "onEnterPip?.let", "onLock?.let", "accessory = castButton")) {
            assertTrue(host, host in more)
        }
        assertTrue("openMoreSubsheet(ControlSheet.EDIT_CONTROLS)" in more)
        assertTrue("if (controlStore.editable)" in more)
    }

    @Test
    fun `editing from the phone or a TV search opens the same device editor`() {
        val phone = source("src/main/kotlin/com/vortx/android/ui/screens/PlaybackSettingsScreen.kt")
        val tv = source("src/main/kotlin/com/vortx/android/ui/tv/TvSettingsScreen.kt")
        assertTrue("PlayerControlEditor(tv" in phone && "R.string.player_controls_edit" in phone)
        assertTrue("PlayerControlEditor(tv = true" in tv && "R.string.player_controls_search" in tv)
        assertTrue("controlEditorLabel, controlSearchTerms" in tv)
        for (host in listOf(phone, tv)) {
            assertTrue("rememberPlayerControlStore(captions.viewer)" in host && "if (controlStore.editable)" in host)
        }
    }

    @Test
    fun `sheet dismissal restores the actual invoking TV control without stale More focus`() {
        val chrome = source("src/main/kotlin/com/vortx/android/player/PlayerChrome.kt")

        assertTrue(chrome.contains("var focusReturnTarget by remember(controlSheet, scrubOwner, controlStore)"))
        assertTrue(chrome.contains("fun openSheetFromControl(sheet: ControlSheet, invoker: FocusRequester)"))
        assertTrue(chrome.contains("val focusTarget = focusReturnTarget ?: tvChromeFocus"))
        assertTrue(chrome.contains("focusReturnTarget = null"))
        assertTrue(chrome.contains("fun openMoreSubsheet(sheet: ControlSheet)"))
        assertTrue(chrome.contains("openMoreSubsheet(sheet: ControlSheet) = controlSheet.openChild(page, sheet)"))
        assertTrue("val requester = shortcutFocus.getValue(action)" in chrome)
        assertTrue("openSheetFromControl(target, requester)" in chrome)
        assertTrue("runCatching { tvMoreFocus.requestFocus() }" in chrome)
        val more = chrome.substringAfter("ControlSheet.MORE ->").substringBefore("ControlSheet.PLAYER_SETTINGS ->")
        assertTrue(more.contains("activate(action, ::openMoreSubsheet)"))
        assertTrue(more.contains("openMoreSubsheet(ControlSheet.PLAYER_SETTINGS)"))
    }

    @Test
    fun `losing a focused shortcut restores More while adding another shortcut never steals focus`() {
        val chrome = source("src/main/kotlin/com/vortx/android/player/PlayerChrome.kt")
        assertTrue("key(controlStore) { controlStore.layout.collectAsState() }" in chrome)
        assertTrue("focusedShortcut?.let { it !in header } == true" in chrome)
        assertTrue("if (lostShortcut && isTvPlayer && controlsVisible && openSheet == ControlSheet.NONE)" in chrome)
        assertTrue("if (it.isFocused) focusedShortcut = action" in chrome)
    }

    @Test
    fun `compact header keeps spoken labels for every remote action`() {
        val chrome = source("src/main/kotlin/com/vortx/android/player/PlayerChrome.kt")
        val header = chrome.substringAfter("if (showTransport) Column(", missingDelimiterValue = "")
            .substringBefore("Row(horizontalArrangement")

        assertTrue(header.contains("contentDescription = stringResource(R.string.player_close_back)"))
        assertTrue(source("src/main/res/values/strings_player_spoken.xml")
            .contains("<string name=\"player_close_back\">Back</string>"))
        assertTrue("stringResource(action.description(isTvPlayer))" in header)
        assertTrue("stringResource(R.string.player_controls_more)" in header)
        val editor = source("src/main/kotlin/com/vortx/android/player/PlayerControlEditor.kt")
        assertTrue("PlayerShortcut.SOURCES -> R.string.player_sources_action_description" in editor)
        assertTrue("PlayerShortcut.AUDIO -> R.string.player_controls_audio" in editor)
        assertTrue("PlayerShortcut.SUBTITLES -> R.string.player_controls_subtitles" in editor)
    }

    @Test
    fun `selection and volume overlays consume Back before player exit`() {
        val chrome = source("src/main/kotlin/com/vortx/android/player/PlayerChrome.kt")
        val selection = chrome.substringAfter("private fun ControlSelectionSheet(")
            .substringBefore("private fun VolumeSheet(")
        val volume = chrome.substringAfter("private fun VolumeSheet(")
            .substringBefore("private fun PlayerErrorOverlay(")

        assertTrue(chrome.contains("BackHandler(enabled = openSheet != ControlSheet.NONE) { stepBack() }"))
        assertTrue(selection.contains("it.enabled && it.opens == restore"))
        assertTrue(selection.contains("if (option.dismissOnPick) onDismiss()"))
        assertTrue(chrome.substringAfter("ControlSheet.VOLUME -> VolumeSheet(")
            .substringBefore("ControlSheet.SUBTITLE ->").contains("onDismiss = stepBack"))
        assertTrue(volume.contains("onClick = onDismiss"))
        assertTrue(selection.contains(".heightIn(min = 48.dp)"))
    }

    @Test
    fun `volume overlay starts on a labeled full-size mute control without duplicate icon action`() {
        val chrome = source("src/main/kotlin/com/vortx/android/player/PlayerChrome.kt")
        val volume = chrome.substringAfter("private fun VolumeSheet(")
            .substringBefore("private fun PlayerErrorOverlay(")

        assertTrue(volume.contains("val muteFocus = remember { FocusRequester() }"))
        assertTrue(volume.contains("muteFocus.requestFocus()"))
        assertTrue(volume.contains(".focusRequester(muteFocus)"))
        assertTrue(volume.contains(".heightIn(min = 48.dp)"))
        assertFalse(volume.contains(".size(28.dp)\n                        .clickable(onClick = onToggleMute)"))
    }

    @Test
    fun `touch levels remain phone only and route to the player with window reset on exit`() {
        val chrome = source("src/main/kotlin/com/vortx/android/player/PlayerChrome.kt")
        val sheet = chrome.substringAfter("private fun VolumeSheet(").substringBefore("private fun PlayerErrorOverlay(")
        val screen = source("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt")
        val editor = source("src/main/kotlin/com/vortx/android/player/PlayerControlEditor.kt")
        assertTrue("if (tv) R.string.player_gesture_volume else R.string.player_controls_levels" in editor)
        val brightness = sheet.substringAfter("if (!isTvPlayer) {").substringBefore("private fun PlayerLevelSlider(")
        val slider = sheet.substringAfter("private fun PlayerLevelSlider(")
        assertTrue(sheet.contains("if (!isTvPlayer) {"))
        assertTrue(brightness.contains("showSystemMediaVolume("))
        assertTrue(brightness.contains("R.string.player_system_media_volume"))
        assertTrue(slider.contains("CustomAccessibilityAction(decrease)"))
        assertTrue(slider.contains("CustomAccessibilityAction(increase)"))
        assertTrue(slider.contains("event.type == KeyEventType.KeyDown"))
        assertTrue(slider.contains("level.remoteStep("))
        assertTrue(slider.contains("PlayerLevel.VOLUME"))
        assertTrue(brightness.contains("PlayerLevel.BRIGHTNESS"))
        assertTrue(brightness.contains("windowBrightnessFraction(activity)"))
        assertTrue(brightness.contains("Use device brightness"))
        assertTrue(slider.contains("contentDescription = label"))
        assertTrue(slider.contains("stateDescription = if (muted)"))
        assertTrue(slider.contains(".heightIn(min = 48.dp)"))
        assertTrue(slider.contains("tvOverlayFocusExitModifier(isTvPlayer)"))
        assertTrue(sheet.contains("Modifier.verticalScroll(rememberScrollState())"))
        assertTrue(sheet.contains("setWindowBrightnessFraction("))
        assertTrue(sheet.contains("clearWindowBrightness("))
        assertTrue(sheet.contains("onSetVolume("))
        assertTrue(screen.contains("clearWindowBrightness(activity)"))
        assertFalse(sheet.contains("setStreamVolume"))
        assertFalse(sheet.contains("Settings.System"))
    }

    @Test
    fun `host dialogs retain More and use the current Back handler before falling through to playback`() {
        val chrome = source("src/main/kotlin/com/vortx/android/player/PlayerChrome.kt")
        val screen = source("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt")
        val more = chrome.substringAfter("ControlSheet.MORE ->").substringBefore("ControlSheet.REPLAY ->")
        val queue = more.substringAfter("onShowQueue?.let").substringBefore("replay?.menu")
        val backup = more.substringAfter("if (playable.isLive && onLiveBackup != null)").substringBefore("liveChannels.forEach")
        for (dialog in listOf(queue, backup)) {
            assertTrue("dismissOnPick = false" in dialog)
            assertFalse("ControlSheet.NONE" in dialog)
        }
        assertTrue("remember(playbackSessionKey) { PlayerSheetState() }" in screen)
        assertTrue("controlSheet.value == ControlSheet.SKIP_EDITOR" in screen)
        assertTrue("onCancel = { controlSheet.back(skipPage) }" in screen)
        assertTrue("controlSheet.page === skipPage" in screen)
        assertTrue("LocalInputModeManager.current.inputMode == InputMode.Keyboard" in chrome)
        assertTrue("playerSheetBackKeys" in screen)
        assertTrue("onBack = stepBack" in chrome)
        val back = chrome.substringAfter("controlSheet.back(page)").substringBefore("BackHandler(")
        for (cancel in listOf("jellyfinVideo?.dismiss()", "jellyfinText?.dismiss()", "jellyfinProgress?.dismiss()",
            "subtitleTimingTools.onLineClose()", "subtitleTimingTools.onEarClose()")) assertTrue(cancel, cancel in back)
        assertTrue("SubtitleTimingRow.R_TAP -> ControlSheet.SUBTITLE_EAR" in chrome)
    }

    private fun source(relative: String): String {
        val candidates = listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
        return candidates.firstOrNull(File::isFile)?.readText()
            ?: error("Could not locate $relative from ${File(".").absolutePath}")
    }
}

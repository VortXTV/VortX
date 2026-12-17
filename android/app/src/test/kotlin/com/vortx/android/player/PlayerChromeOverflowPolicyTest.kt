package com.vortx.android.player

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class PlayerChromeOverflowPolicyTest {
    @Test
    fun `narrow phone placement keeps only source and track actions plus More in the header`() {
        val placement = fullyPopulatedPlacement()

        assertEquals(
            listOf(
                PlayerChromeHeaderAction.SOURCES,
                PlayerChromeHeaderAction.AUDIO,
                PlayerChromeHeaderAction.SUBTITLES,
                PlayerChromeHeaderAction.MORE,
            ),
            placement.header,
        )
        assertTrue(PlayerChromeOverflowAction.QUALITY in placement.overflow)
        assertTrue(PlayerChromeOverflowAction.EPISODES in placement.overflow)
        assertTrue(PlayerChromeOverflowAction.VOLUME in placement.overflow)
        assertTrue(PlayerChromeOverflowAction.CAST in placement.overflow)
    }

    @Test
    fun `TV placement uses the same fixed header so remote focus never depends on width`() {
        val placement = fullyPopulatedPlacement()

        assertEquals(PlayerChromeHeaderAction.entries, placement.header)
        assertTrue(PlayerChromeOverflowAction.PIP in placement.overflow)
        assertTrue(PlayerChromeOverflowAction.LOCK in placement.overflow)
        assertTrue(PlayerChromeOverflowAction.SETTINGS in placement.overflow)
    }

    @Test
    fun `unavailable secondary actions are absent while core More actions remain reachable`() {
        val placement = playerChromeActionPlacement(
            hasQualityChoices = false,
            hasEpisodes = false,
            hasChapters = false,
            canShare = false,
            hasPip = false,
            hasLock = false,
            hasCastSlot = false,
        )

        assertFalse(PlayerChromeOverflowAction.QUALITY in placement.overflow)
        assertFalse(PlayerChromeOverflowAction.EPISODES in placement.overflow)
        assertFalse(PlayerChromeOverflowAction.CHAPTERS in placement.overflow)
        assertFalse(PlayerChromeOverflowAction.SHARE in placement.overflow)
        assertTrue(PlayerChromeOverflowAction.VOLUME in placement.overflow)
        assertTrue(PlayerChromeOverflowAction.SPEED in placement.overflow)
        assertTrue(PlayerChromeOverflowAction.ASPECT_RATIO in placement.overflow)
        assertTrue(PlayerChromeOverflowAction.SETTINGS in placement.overflow)
    }

    @Test
    fun `sheet dismissal restores the actual invoking TV control without stale More focus`() {
        val chrome = source("src/main/kotlin/com/vortx/android/player/PlayerChrome.kt")

        assertTrue(chrome.contains("var focusReturnTarget by remember { mutableStateOf<FocusRequester?>(null) }"))
        assertTrue(chrome.contains("fun openSheetFromControl(sheet: ControlSheet, invoker: FocusRequester)"))
        assertTrue(chrome.contains("val focusTarget = focusReturnTarget ?: tvChromeFocus"))
        assertTrue(chrome.contains("focusReturnTarget = null"))
        assertTrue(chrome.contains("fun openMoreSubsheet(sheet: ControlSheet)"))
        assertTrue(chrome.contains("openSheetFromControl(sheet, tvMoreFocus)"))
        assertTrue(chrome.contains("openSheetFromControl(ControlSheet.SOURCES, tvSourcesFocus)"))
        assertTrue(chrome.contains("openSheetFromControl(ControlSheet.AUDIO, tvAudioFocus)"))
        assertTrue(chrome.contains("openSheetFromControl(ControlSheet.SUBTITLE, tvSubtitleFocus)"))
        val more = chrome.substringAfter("ControlSheet.MORE ->").substringBefore("ControlSheet.PLAYER_SETTINGS ->")
        assertTrue(more.contains("openMoreSubsheet(ControlSheet.VOLUME)"))
        assertTrue(more.contains("openMoreSubsheet(ControlSheet.PLAYER_SETTINGS)"))
    }

    @Test
    fun `compact header keeps spoken labels for every remote action`() {
        val chrome = source("src/main/kotlin/com/vortx/android/player/PlayerChrome.kt")
        val header = chrome.substringAfter("if (controlsVisible) Column(")
            .substringBefore("Row(horizontalArrangement")

        assertTrue(header.contains("contentDescription = stringResource(R.string.player_close_back)"))
        assertTrue(source("src/main/res/values/strings_player_spoken.xml")
            .contains("<string name=\"player_close_back\">Back</string>"))
        assertTrue(header.contains("sourcesDescription"))
        assertTrue(header.contains("\"Audio and output settings\""))
        assertTrue(header.contains("\"Subtitles\""))
        assertTrue(header.contains("\"More player controls\""))
    }

    @Test
    fun `selection and volume overlays consume Back before player exit`() {
        val chrome = source("src/main/kotlin/com/vortx/android/player/PlayerChrome.kt")
        val selection = chrome.substringAfter("private fun ControlSelectionSheet(")
            .substringBefore("private fun VolumeSheet(")
        val volume = chrome.substringAfter("private fun VolumeSheet(")
            .substringBefore("private fun PlayerErrorOverlay(")

        assertTrue(selection.contains("BackHandler { onDismiss() }"))
        assertTrue(volume.contains("BackHandler { onDismiss() }"))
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
        assertTrue(chrome.contains("if (isTvPlayer) \"Volume\" else \"Volume and brightness\""))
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

    private fun fullyPopulatedPlacement() = playerChromeActionPlacement(
        hasQualityChoices = true,
        hasEpisodes = true,
        hasChapters = true,
        canShare = true,
        hasPip = true,
        hasLock = true,
        hasCastSlot = true,
    )

    private fun source(relative: String): String {
        val candidates = listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
        return candidates.firstOrNull(File::isFile)?.readText()
            ?: error("Could not locate $relative from ${File(".").absolutePath}")
    }
}

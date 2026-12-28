package com.vortx.android.player

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PlaybackProblemWiringTest {
    private val root = File("src/main/kotlin/com/vortx/android")
    private fun source(path: String) = File(root, "$path.kt").readText()

    @Test fun idleNeverTakesOverlayFocusAndDeliberateRecordingKeepsItsActions() {
        for (visible in listOf(false, true)) {
            assertFalse(PlaybackProblemUi.Mode.IDLE.showsShortcut(visible))
            assertTrue(PlaybackProblemUi.Mode.ACTIVE.showsShortcut(visible))
            assertTrue(PlaybackProblemUi.Mode.REPORT.showsShortcut(visible) == visible)
        }
    }

    @Test fun inFlightReplacementDoesNotSurfaceThePreviousSourceFailure() {
        val chrome = source("player/PlayerChrome")
        val recovery = chrome.substringAfter("val recoveryProblem = ").substringBefore("val problemFocus = ")
        assertTrue("!sourceSwitching" in recovery)
        assertTrue("state.hasError || sourceSwitchError != null" in recovery)
        assertTrue("problem = recoveryProblem" in chrome.substringAfter("if (state.hasError && openSheet"))
        for (sheet in listOf("SOURCES", "QUALITY")) {
            val body = chrome.substringAfter("ControlSheet.$sheet ->").substringBefore("\n            ControlSheet.")
            assertTrue(sheet, "problemOption(recoveryProblem, quickMark = true)" in body)
        }
    }

    @Test fun connectingErrorRecoveryAndLiveUseTheCommonPlaybackLifetime() {
        val screen = source("player/PlayerScreen")
        val chrome = source("player/PlayerChrome")
        for (host in listOf("ui/VortXApp", "ui/tv/TvApp", "ui/screens/ServerLibraryScreen")) {
            assertTrue(host, "PlayerScreen(" in source(host))
        }
        val init = screen.substringAfter("val problem = rememberPlaybackProblem(").substringBefore("if (engine == null) {")
        assertTrue("engineHolder, originalPlaybackOwner, engine" in init)
        assertFalse("isLive" in init)
        val connecting = screen.substringAfter("private fun ConnectingPlayer(").substringBefore("val connectingFocus")
        assertTrue("recorder?.takeIf { it.mode.showsShortcut(controlsVisible = true) }" in connecting)
        val focus = chrome.substringAfter("val problemFocus = ").substringBefore("var focusReturnTarget")
        assertTrue("problem.mode.showsShortcut(controlsVisible)" in focus)
        assertFalse("isBuffering" in focus || "startupEvidence" in focus)
        assertTrue("down = problemFocus ?: tvTransportFocus" in chrome)
        assertTrue("PlaybackProblemControls(" in screen.substringAfter("private fun ConnectingPlayer("))
        assertTrue("PlaybackProblemControls(" in chrome.substringAfter("private fun PlayerErrorOverlay("))
        for (sheet in listOf("MORE", "INFO", "SOURCES", "QUALITY")) {
            val body = chrome.substringAfter("ControlSheet.$sheet ->").substringBefore("\n            ControlSheet.")
            assertTrue(sheet, "problemOption(" in body)
        }
    }

    @Test fun backingOutOfProblemReviewKeepsThePanelButCompletionRetiresOnlyItsOrigin() {
        val chrome = source("player/PlayerChrome")
        val dialog = source("player/PlaybackProblemControls").substringAfter("private fun ProblemDialog(")
        assertTrue("dismissOnPick = false, onPick = problem::show" in chrome)
        assertTrue("onDismissRequest = problem::close" in dialog)
        assertTrue("playerSheetBackKeys(problem, problem::close)" in dialog)
        assertTrue("!problem.open && sheets.page === origin" in dialog)
        for (action in listOf("close", "start", "discard")) assertTrue("finish(problem::$action)" in dialog)
    }

    @Test fun recorderHasNoLogOrSharePathAndNoBackgroundLifetime() {
        val controls = source("player/PlaybackProblemControls")
        assertTrue("Lifecycle.Event.ON_PAUSE" in controls && "problem.retire()" in controls)
        assertTrue("!activity.isInPictureInPictureMode" in controls)
        assertTrue("SecureFlagPolicy.SecureOn" in controls)
        assertTrue("!tv && open && mode == Mode.REPORT && reviewed === rows && admitted()" in controls)
        for (token in listOf("DiagnosticsLog", "DiagnosticExportServer", "ACTION_SEND", "rememberSaveable",
            "SharedPreferences", "System.currentTimeMillis", "readPlaybackInfo(", ".title", ".url")) {
            assertFalse(token, token in controls || token in source("player/PlaybackProblem"))
        }
        // A closed private session remains private. Both the original and the mounted source must veto capture.
        if ("val privateSession" in source("model/Media")) {
            val init = source("player/PlayerScreen").substringAfter("val problem = rememberPlaybackProblem(")
                .substringBefore("if (engine == null) {")
            assertTrue("playable.privateSession != null" in init && "currentPlayable.privateSession != null" in init)
        }
    }
}

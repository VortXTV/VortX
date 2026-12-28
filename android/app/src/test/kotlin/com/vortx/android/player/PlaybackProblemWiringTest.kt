package com.vortx.android.player

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PlaybackProblemWiringTest {
    private val root = File("src/main/kotlin/com/vortx/android")
    private fun source(path: String) = File(root, "$path.kt").readText()

    @Test fun connectingErrorRecoveryAndLiveUseTheCommonPlaybackLifetime() {
        val screen = source("player/PlayerScreen")
        val chrome = source("player/PlayerChrome")
        for (host in listOf("ui/VortXApp", "ui/tv/TvApp", "ui/screens/ServerLibraryScreen")) {
            assertTrue(host, "PlayerScreen(" in source(host))
        }
        val init = screen.substringAfter("val problem = rememberPlaybackProblem(").substringBefore("if (engine == null) {")
        assertTrue("engineHolder, originalPlaybackOwner, engine" in init)
        assertFalse("isLive" in init)
        assertTrue("PlaybackProblemControls(" in screen.substringAfter("private fun ConnectingPlayer("))
        assertTrue("PlaybackProblemControls(" in chrome.substringAfter("private fun PlayerErrorOverlay("))
        for (sheet in listOf("MORE", "INFO", "SOURCES", "QUALITY")) {
            val body = chrome.substringAfter("ControlSheet.$sheet ->").substringBefore("\n            ControlSheet.")
            assertTrue(sheet, "problemOption(" in body)
        }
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

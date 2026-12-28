package com.vortx.android.player

import java.io.File
import org.junit.Assert.*
import org.junit.Test

class PlayerMiniWiringTest {
    private fun source(path: String): String {
        val name = "src/main/kotlin/com/vortx/android/$path.kt"
        return listOf(name, "app/$name", "android/app/$name").map(::File).first { it.isFile }.readText()
    }

    @Test fun dockingOnlyResizesTheMountedSurfaceOnTheCurrentBrowsePage() {
        val screen = source("player/PlayerScreen")
        assertEquals(1, "engine.VideoSurface(".toRegex(RegexOption.LITERAL).findAll(screen).count())
        assertTrue("miniVideoSurface(" in screen)
        val binding = screen.substringAfter("val mini = rememberPlayerMini(").substringBefore("val dock =")
        assertTrue("pip.canDock() && ownsBrowser()" in binding && "::userTogglePlayback" in binding && "::exitPlayer" in binding)
        val dock = source("player/PlayerMini")
        for (guard in listOf("ControlSheet.BROWSE", "sheet.page === page", "onDispose", "Lifecycle.State.RESUMED"))
            assertTrue(guard, guard in dock)
        for (mutation in listOf(".VideoSurface(", "seekTo(", "userPlay(", "userPause(", "setMediaItem("))
            assertFalse(mutation, mutation in dock)
        assertTrue("MiniPlayerBar(" in source("player/PlayerBrowser"))
        assertTrue("R.string.mini_player" in source("player/PlayerChrome"))
    }

    @Test fun recreatedOrLatePictureHasNoRouteToInherit() {
        for (host in listOf("MainActivity", "ui/tv/TvActivity")) {
            val activity = source(host)
            assertTrue(host, "if (!pictureHost.install(this)) return" in activity)
            assertTrue(host, activity.indexOf("pictureHost.install(this)") < activity.indexOf("setContent {"))
        }
        val pip = source("player/PlayerPip")
        assertTrue("window?.active() != true" in pip)
        assertTrue("activity.finish()" in pip)
        assertFalse("setAutoEnterEnabled(true)" in pip)
    }

    @Test fun bothPresentationsCheckThePhysicalOutputBeforeDispatch() {
        val screen = source("player/PlayerScreen")
        assertTrue("route = { routeChangedAtMs }" in screen)
        val mini = source("player/PlayerMini")
        assertTrue("remember(page)" in mini && "source.matches(" in mini)
        val pip = source("player/PlayerPip")
        assertTrue("source.matches(" in pip && "engine.state.value.seekLoad" in pip)
    }

    @Test fun aSystemWindowCannotStartAnUnrelatedSourceOnFailureOrCompletion() {
        val screen = source("player/PlayerScreen")
        val retry = screen.substringAfter("val dispatch = currentOnSourceFailed").substringBefore("sourceFailureDispatched = true")
        assertTrue("pip.isInPip" in retry)
        val finish = screen.substringAfter("progressTimeline.finish(s.positionMs, s.durationMs)").substringBefore("if (isLocalSession)")
        assertTrue("pip.isInPip" in finish && "retirePlayer()" in finish)
    }

    @Test fun actualHostAndMountedViewerOwnBothPictureSurfaces() {
        val screen = source("player/PlayerScreen")
        val admission = screen.substringAfter("val pip = rememberPlayerPip(").substringBefore("val showStartupCover")
        for (guard in listOf("playerAuthority", "evidenceActive()", "canObserveLocalBuffering", "castManager.state.value",
            "currentPlayable.providerIsCurrent()", "withCurrentSubtitleOwnerState", "playbackSessionKey", "controlSheet"))
            assertTrue(guard, guard in admission)
        val pip = source("player/PlayerPip")
        for (term in listOf("FEATURE_PICTURE_IN_PICTURE", "activityDeclaresPip", "activity.isInPictureInPictureMode",
            "lease.retire()", "setAutoEnterEnabled(false)", "RECEIVER_NOT_EXPORTED", "lease.accepts"))
            assertTrue(term, term in pip)
        for (host in listOf("MainActivity", "ui/tv/TvActivity")) {
            assertFalse(host, "PlayerPipBridge.onUserLeaveHint" in source(host))
        }
    }
}

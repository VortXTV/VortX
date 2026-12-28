package com.vortx.android.player

import java.io.File
import org.junit.Assert.*
import org.junit.Test

class ReplayRoutingTest {
    private fun source(name: String): String {
        val path = "src/main/kotlin/com/vortx/android/player/$name.kt"
        return listOf(path, "app/$path", "android/app/$path").map(::File).first { it.isFile }.readText()
    }

    @Test fun bothHostsUseTheSameMoreSheetWithoutAddingAPersistedActionOrAnExternalCaptionSearch() {
        val chrome = source("PlayerChrome")
        val screen = source("PlayerScreen")
        assertTrue(chrome.contains("openMoreSubsheet(ControlSheet.REPLAY)"))
        assertTrue(chrome.contains("ControlSheet.REPLAY ->"))
        assertFalse(source("PlayerControlLayout").contains("REPLAY"))
        assertTrue(screen.contains("rememberPlayerReplay("))
        val host = source("PlayerReplay")
        assertTrue(host.contains("TrackSelector.preferredCaption("))
        for (forbidden in listOf("rememberSeriesSubtitle", "selectPrimarySubtitle", "beginSubtitleSelection",
            "addExternalSubtitle", "selectExternalSubtitle", "SubtitlePool", "SubtitleAddonService")) {
            assertFalse(forbidden, forbidden in host)
        }
    }

    @Test fun lateMarkerResolutionRechecksRepeatAndNeverLocksTheAutomaticEndingCountdown() {
        val screen = source("PlayerScreen")
        assertTrue("replayAutomaticTails(skipSegments, waitingForMarkers" in screen)
        assertTrue("replay?.looping == true && !tailSegment" in screen)
        val host = source("PlayerReplay")
        assertTrue("LaunchedEffect(session, status, automaticTails" in host)
        assertTrue("rememberUpdatedState(automaticTails)" in host)
    }

    @Test fun onlySupportedEmbeddedMedia3TextCanBeTemporarilyOverriddenAndFrameStepStaysHidden() {
        val exo = source("ExoPlayerEngine")
        assertFalse("override fun stepFrame(" in exo)
        assertTrue(exo.contains("override fun canReplay("))
        val admission = exo.substringAfter("override fun canReplay(").substringBefore("override fun play()")
        for (gate in listOf("isPlayingAd", "isCurrentMediaItemSeekable", "isCurrentMediaItemLive", "isCurrentMediaItemDynamic",
            "COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM", "embeddedReferenceLoad", "isSubtitleSelectionCurrent",
            "FORMAT_HANDLED", "vortx-sidecar:", "currentManifest", "setOverrideForType", "clearOverridesOfType")) {
            assertTrue(gate, gate in admission)
        }
        assertFalse("setMediaSource(" in admission)
        assertFalse("beginSubtitleSelection()" in admission)
    }
}

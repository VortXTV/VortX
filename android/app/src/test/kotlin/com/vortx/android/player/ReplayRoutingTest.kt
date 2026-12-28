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

    @Test fun onlyManualTransportAndCommittedScrubsCanStartRewindSubtitles() {
        val screen = source("PlayerScreen")
        val chrome = source("PlayerChrome")
        assertTrue("rewindInput.manual { engine.seekBy(deltaMs) }" in screen)
        assertTrue("rewindInput.manual { userSeekLocalTo(target) }" in screen)
        assertTrue("rewindInput.manual { userSeekLocalTo((duration * percentage)" in screen)
        assertTrue("if (steps.chapterEdges) userSeekLocalTo(target)" in screen)
        assertFalse("rewindInput.manual" in screen.substringAfter("fun seekLocalTo(").substringBefore("fun userSeekLocalBy("))
        assertFalse("rewindInput.manual" in screen.substringAfter("fun userSeekLocalTo(").substringBefore("fun userSetPlaying("))
        assertTrue("chapterOptions(chapters, state.positionMs, onSeek)" in chrome)
        assertTrue("externalResults.launch(state.durationMs, current, onSeek)" in chrome)
        assertTrue("prevTarget?.let(onSeek)" in chrome && "nextTarget?.let(onSeek)" in chrome)
        assertTrue("onScrubCommit((it * duration).toLong())" in chrome)
        assertTrue("onScrubCommit, onInteraction, replayScrub" in chrome)
        val system = source("PlayerMediaSession").substringAfter("override fun handleSeek(").substringBefore("override fun handleRelease")
        assertTrue("Player.COMMAND_SEEK_BACK" in system && "Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM" in system)
        assertTrue("positionMs != C.TIME_UNSET" in system && "rewindInput.manual" in system)
    }

    @Test fun rewindIsViewerLocalAndIndependentOfMuteAndReplay() {
        val screen = source("PlayerScreen").substringAfter("val replay = rememberPlayerReplay(").substringBefore("val introPrompts")
        assertTrue("playable.privateSession == null" in screen && "currentPlayable.privateSession == null" in screen)
        assertTrue("captionSettings.personal" in screen)
        val host = source("PlayerReplay")
        assertTrue("engine.isSubtitleSelectionCurrent(original)" in host)
        assertTrue("engine.showReplaySubtitle(" in host)
        assertTrue("session.cancelRewind()" in host)
        assertTrue("status.rewindDeadlineMs" in host)
        val chrome = source("PlayerChrome").substringAfter("private fun replayOptions(").substringBefore("private fun problemOption(")
        assertTrue("menu.rewind" in chrome && "R.string.player_replay_rewind" in chrome)
        assertTrue("R.string.player_replay_mute" in chrome && "ReplayAction.SUBTITLES" in chrome)
    }
}

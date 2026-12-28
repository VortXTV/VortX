package com.vortx.android.player

import com.vortx.android.player.subtitles.SubtitleKind
import com.vortx.android.player.subtitles.SubtitleTimingOriginalReason
import com.vortx.android.player.subtitles.SubtitleTimingSession
import com.vortx.android.player.subtitles.SubtitleTimingState
import com.vortx.android.player.subtitles.SubtitleTimingStatus
import java.io.File
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Which player may run the automatic attempt (design S1 table and decision 26). libmpv checks; Media3 is
 * treated as not able to check, so the viewer reads ST_ORIGINAL_PLAYER and the setting governs only the
 * community shift there. The answer comes from the engine that is playing, never from a constant.
 */
class SubtitleTimingPlayerCapabilityContractTest {
    @Test fun thePlayingEngineSaysWhetherItCanCheckAndOnlyLibmpvCan() {
        val capabilities = source("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt")
            .substringAfter("fun subtitleTimingCapabilities(): SubtitleTimingCapabilities {")
            .substringBefore("\n    }\n")
        assertTrue(capabilities, capabilities.contains("playerCanCheck = engine.canCheckSubtitleTiming,"))
        assertFalse(capabilities, capabilities.contains("playerCanCheck = true"))

        val engine = source("src/main/kotlin/com/vortx/android/player/PlayerEngine.kt")
        assertTrue(engine, engine.contains("val canCheckSubtitleTiming: Boolean get() = false"))
        assertTrue(source("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt")
            .contains("override val canCheckSubtitleTiming: Boolean = true"))
        assertFalse("Media3 keeps the default", source("src/main/kotlin/com/vortx/android/player/ExoPlayerEngine.kt")
            .contains("canCheckSubtitleTiming"))
    }

    // H6: the viewer's pick runs inside the timing host's mount, after the delay of the subtitle before it is
    // reset, never straight from the list. Turning subtitles off has no delay to protect and stays direct.
    @Test fun aPickedTrackIsSelectedInsideTheTimingMountAfterTheReset() {
        val screen = source("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt")
        val pick = screen.substringAfter("fun selectPrimarySubtitle(id: Int?, admit: () -> Boolean = { true }) {").substringBefore("\n    }\n")
        assertFalse(pick, pick.contains("        engine.selectSubtitleTrack(id)\n        mountShownSubtitleTiming(track)"))
        assertTrue(pick, pick.contains("mountShownSubtitleTiming(track, { admit() && " +
            "engine.state.value.subtitleTracks.singleOrNull { it.id == id } == track &&"))
        assertTrue(pick, pick.contains("id != engine.secondarySubtitleId }) { engine.selectSubtitleTrack(id) }"))
        val off = pick.substringAfter("if (track == null) {", "").substringBefore("\n        }\n", "")
        assertTrue(off, off.contains("rewindInput.rememberTrack(current.seekLoad, it)"))
        assertTrue(off, off.endsWith("engine.selectSubtitleTrack(id)\n            mountShownSubtitleTiming(null)\n            return"))
        val mount = screen.substringAfter("fun mountShownSubtitleTiming(track: PlayerTrack?, admit: () -> Boolean = { true }, select: () -> Unit = {}) {")
            .substringBefore("\n    }\n")
        assertTrue(mount, mount.contains("latestSubtitleEngine === engine && admit()"))
        assertTrue(mount, mount.contains("request = null, admit = admit) { if (admit()) select() }"))
        assertTrue(screen.contains("is WatchPartyPhone.Choice.Subtitle -> selectPrimarySubtitle(choice.id, admitted)"))
        assertFalse("the pick never runs before the host mount", mount.substringBefore("subtitleTimingHost.mount(")
            .contains("select()"))
        // The embedded delay is the engine's own answer for the video's tracks, so it does not depend on whether an
        // overlay from the subtitle before is still on screen when the capabilities are read.
        val capabilities = screen.substringAfter("fun subtitleTimingCapabilities(): SubtitleTimingCapabilities {")
            .substringBefore("\n    }\n")
        assertTrue(capabilities, capabilities.contains("embeddedDelay = engine.embeddedSubtitleDelayAvailable,"))
        assertTrue(source("src/main/kotlin/com/vortx/android/player/PlayerEngine.kt")
            .contains("val embeddedSubtitleDelayAvailable: Boolean get() = subtitleDelayAvailable"))
        assertTrue(source("src/main/kotlin/com/vortx/android/player/ExoPlayerEngine.kt")
            .contains("override val embeddedSubtitleDelayAvailable: Boolean get() = false"))
    }

    @Test fun onMedia3AnAddonSubtitleIsLeftAsDeliveredAndTheStatusSaysThisPlayerCannotCheck() = runBlocking {
        val session = SubtitleTimingSession(null)
        val calls = mutableListOf<String>()
        val host = PlayerSubtitleTimingHost(session, RecordingPort(calls))
        host.updateCapabilities(SubtitleTimingCapabilities(
            settingOn = true, communityGate = true, playerCanCheck = false, embeddedDelay = false, externalDelay = true))
        val request = PlayerSubtitleSelection(Any(), Any(), null)
        host.mount("addon:a", SubtitleKind.ADDON, eligible = true, record = null, request = request) { calls += "raw" }
        assertEquals(listOf("reset", "raw"), calls)
        assertEquals(SubtitleTimingState.Original(SubtitleTimingOriginalReason.PLAYER_CANNOT), session.timingState)
        assertEquals(listOf(SubtitleTimingStatus.ST_ORIGINAL_PLAYER), host.ui.value.statusRows.map { it.entry })
    }

    private class RecordingPort(private val calls: MutableList<String>) : PlayerSubtitleTimingPort {
        override suspend fun resetDelay(): Boolean = true.also { calls += "reset" }
        override fun applyDelay(seconds: Double): Boolean = true.also { calls += "delay $seconds" }
        override suspend fun mountPrepared(
            key: String,
            base: com.vortx.android.player.subtitles.SubtitleMountBase,
            srt: ByteArray?,
        ): PlayerSubtitleMountResult = PlayerSubtitleMountResult.MOUNTED.also { calls += "prepared $key" }
        override suspend fun originalCues(key: String): List<com.vortx.android.player.subtitles.TimedCue>? = null
        override suspend fun parsedCues(srt: ByteArray): List<com.vortx.android.player.subtitles.TimedCue>? = null
        override fun reselect(key: String, base: com.vortx.android.player.subtitles.SubtitleMountBase): Boolean =
            true.also { calls += "reselect $key" }
        override suspend fun remountRaw(key: String, bind: (PlayerSubtitleSelection) -> Unit): Boolean = false
        override fun save(key: String, record: com.vortx.android.player.subtitles.SubtitleTimingRecord?) { calls += "save $key" }
    }

    private fun source(relative: String): String =
        listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
            .firstOrNull(File::isFile)?.readText() ?: error("Could not find $relative")
}

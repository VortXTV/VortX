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

package com.vortx.android.player.mpv

import java.io.File
import org.junit.Assert.assertTrue
import org.junit.Test

/** The libmpv engine writes the per-load timing lines (Apple MPVMetalViewController narrate lines). */
class MpvLoadTimingContractTest {
    private val source = File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()

    @Test fun `every loadfile is stamped before the command and logged after it`() {
        val load = source.substringAfter("override fun load(playable: Playable)").substringBefore("override fun play(")
        val begin = load.indexOf("loadTimingLedger.begin(loadGeneration, playable.url, playable.startPositionMs, openedUrl = target, mount = playable.mountIdentity)")
        val mark = load.indexOf("BingeHandoffTrace.recorder.mark(BingeHandoffMark.LOADFILE, playable.url, playable.mountIdentity)")
        // The command opens the load's target: the add-on link, or the prepared final URL the engine adopted for it.
        val command = load.indexOf("mpv.loadFileWithEntryID(target)")
        val issued = load.indexOf("loadTimingLedger.issued(metadataEntryID, clockFallback)")
        assertTrue("stamped before the command", begin in 0 until command && mark in 0 until command)
        assertTrue("logged after the command returns", issued > command)
        assertTrue(load.contains("if (playable.isTrailer) loadTimingLedger.clear()"))
        assertTrue(load.contains("DiagnosticsLog.log(\"player\", line)"))
    }

    @Test fun `start-file, open stats and audio mark the bound load`() {
        val start = source.substringAfter("override fun eventStartFile(entryID: Long) {").substringBefore("override fun event(id: Int)")
        assertTrue(start.contains("loadTimingLedger.startFile(entryID, subtitleLoadGeneration.get())"))
        assertTrue(start.contains("BingeHandoffTrace.recorder.mark(BingeHandoffMark.START_FILE, owner.url, owner.mount)"))
        val events = source.substringAfter("override fun event(id: Int) {").substringBefore("init {")
        val loaded = events.substringAfter("MPVLib.Event.FILE_LOADED -> {").substringBefore("MPVLib.Event.VIDEO_RECONFIG")
        assertTrue(loaded.contains("owner.openStats(mpv.getPropertyString(PROP_FILE_FORMAT), mpv.getPropertyString(PROP_DEMUXER_CACHE_STATE))"))
        assertTrue(loaded.contains("BingeHandoffTrace.recorder.mark(BingeHandoffMark.LOADED, owner.url, owner.mount)"))
        val audio = events.substringAfter("MPVLib.Event.AUDIO_RECONFIG -> {").substringBefore("MPVLib.Event.QUEUE_OVERFLOW")
        assertTrue(audio.contains("if (owner != null && mpv.getPropertyString(PROP_CURRENT_AO) != null)"))
        assertTrue(audio.contains("BingeHandoffTrace.recorder.mark(BingeHandoffMark.AUDIO, owner.url, owner.mount)"))
        for (callback in listOf(loaded, audio)) {
            assertTrue(callback.indexOf("currentLoadTimingLocked()") in 0 until callback.indexOf("refreshTracks("))
        }
        val timing = source.substringAfter("private fun currentLoadTimingLocked()").substringBefore("\n    }")
        assertTrue(timing.contains("metadataLoadIdentity.acceptsClock(generation)) return null"))
        assertTrue(timing.contains("loadTimingLedger.currentOwner(generation)"))
        assertTrue(source.contains("private const val PROP_FILE_FORMAT = \"file-format\""))
        assertTrue(source.contains("private const val PROP_DEMUXER_CACHE_STATE = \"demuxer-cache-state\""))
    }
}

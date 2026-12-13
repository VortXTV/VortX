package com.vortx.android.player.mpv

import java.io.File
import org.junit.Assert.assertTrue
import org.junit.Test

/** The libmpv engine writes the per-load timing lines (Apple MPVMetalViewController narrate lines). */
class MpvLoadTimingContractTest {
    private val source = File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()

    @Test fun `every loadfile is stamped before the command and logged after it`() {
        val load = source.substringAfter("override fun load(playable: Playable)").substringBefore("override fun play(")
        val begin = load.indexOf("loadTimingLedger.begin(loadGeneration, playable.url, playable.startPositionMs, openedUrl = target)")
        val mark = load.indexOf("BingeHandoffTrace.recorder.mark(BingeHandoffMark.LOADFILE, playable.url)")
        // The command opens the load's target: the add-on link, or the prepared final URL the engine adopted for it.
        val command = load.indexOf("mpv.loadFileWithEntryID(target)")
        val issued = load.indexOf("loadTimingLedger.issued(metadataEntryID)")
        assertTrue("stamped before the command", begin in 0 until command && mark in 0 until command)
        assertTrue("logged after the command returns", issued > command)
        assertTrue(load.contains("if (playable.isTrailer) loadTimingLedger.clear()"))
        assertTrue(load.contains("DiagnosticsLog.log(\"player\", line)"))
    }

    @Test fun `start-file, open stats and audio mark the bound load`() {
        val start = source.substringAfter("override fun eventStartFile(entryID: Long) {").substringBefore("override fun event(id: Int)")
        assertTrue(start.contains("loadTimingLedger.startFile(entryID)"))
        assertTrue(start.contains("BingeHandoffTrace.recorder.mark(BingeHandoffMark.START_FILE, owner)"))
        val events = source.substringAfter("override fun event(id: Int) {").substringBefore("init {")
        val loaded = events.substringAfter("MPVLib.Event.FILE_LOADED -> {").substringBefore("MPVLib.Event.VIDEO_RECONFIG")
        assertTrue(loaded.contains("loadTimingLedger.loaded(mpv.getPropertyString(PROP_FILE_FORMAT), mpv.getPropertyString(PROP_DEMUXER_CACHE_STATE))"))
        assertTrue(loaded.contains("BingeHandoffTrace.recorder.mark(BingeHandoffMark.LOADED, owner)"))
        val audio = events.substringAfter("MPVLib.Event.AUDIO_RECONFIG -> {").substringBefore("MPVLib.Event.QUEUE_OVERFLOW")
        assertTrue(audio.contains("if (mpv.getPropertyString(PROP_CURRENT_AO) != null)"))
        assertTrue(audio.contains("BingeHandoffTrace.recorder.mark(BingeHandoffMark.AUDIO, it)"))
        assertTrue(source.contains("private const val PROP_FILE_FORMAT = \"file-format\""))
        assertTrue(source.contains("private const val PROP_DEMUXER_CACHE_STATE = \"demuxer-cache-state\""))
    }
}

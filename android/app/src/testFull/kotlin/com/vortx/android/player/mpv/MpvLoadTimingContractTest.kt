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
        val command = load.indexOf("mpv.loadFileWithEntryID(target, playable.episodeOpeningLanguage())")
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

    @Test fun `a pause or seek command cancels observation even if native callbacks are blocked`() {
        for (start in listOf("override fun pause()", "override fun togglePause()", "private fun issueSeek(")) {
            val body = source.substringAfter(start).substringBefore("\n    }")
            assertTrue("revoke before native command in $start",
                body.indexOf("videoStartupProbe.retire()") in 0 until body.indexOf("mpv."))
        }
    }

    @Test fun `a silent startup is sampled before the first synchronous native read and retired with the file`() {
        val events = source.substringAfter("override fun event(id: Int) {").substringBefore("init {")
        val loaded = events.substringAfter("MPVLib.Event.FILE_LOADED -> {").substringBefore("MPVLib.Event.VIDEO_RECONFIG")
        val issued = source.substringAfter("val metadataEntryID = mpv.loadFileWithEntryID(target, playable.episodeOpeningLanguage())")
            .substringBefore("loadTimingLedger.issued(")
        for ((body, witness) in listOf(loaded to "metadataLoadIdentity.loaded()", issued to "metadataLoadIdentity.commandReturned(")) {
            val armed = body.indexOf("probeLoadedVideoLocked()")
            val link = body.indexOf(witness)
            assertTrue("probe after $witness", link >= 0 && armed > link)
            assertTrue("native reads may never return", armed < body.indexOf("reconcileSessionAudioPresetLocked()"))
        }
        val probe = source.substringAfter("private fun probeLoadedVideoLocked()").substringBefore("\n    }")
        assertTrue(probe.contains("metadataLoadIdentity.ownsLoadedEvent(generation)"))
        assertTrue(probe.contains("DiagnosticsLog.probeEnabled"))
        assertTrue(probe.contains("videoStartupProbe.loaded(generation)"))
        assertTrue("use the opt-in channel", source.contains("DiagnosticsLog.probe(\"player\")"))
        assertTrue(events.contains("videoStartupProbe.event(id)"))
        for (start in listOf("override fun eventTerminal(", "override fun eventStartFile(",
            "override fun onEnterBackground(", "override fun release(", "override fun load(playable: Playable)")) {
            assertTrue("retire on $start", source.substringAfter(start).substringBefore("override fun ")
                .contains("videoStartupProbe.retire()"))
        }
    }
}

package com.vortx.android.player

import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import org.junit.Assert.*
import org.junit.Test

class PlaybackMeterWiringTest {
    private fun source(file: String, variant: String = "main") =
        File("src/$variant/kotlin/com/vortx/android/$file.kt").readText()

    @Test fun bothHostsOpenOnlyOnDemandInsideGuardedInfo() {
        val info = source("player/PlayerChrome").substringAfter("ControlSheet.INFO ->")
            .substringBefore("ControlSheet.GAMEPAD_SHORTCUTS ->")
        assertTrue("playback_meter_start" in info && "playback_meter_stop" in info)
        assertTrue("if (showMeters)" in info && "PlaybackInfoRows" in info)
        val screen = source("player/PlayerScreen").substringAfter("playbackMeters = {").substringBefore("serverVideoChoices =")
        for (guard in listOf("playbackInfoActive()", "sourceSwitchState.playable === currentPlayable",
            "routeChangedAtMs", "readRevision()", "playerState.seekLoad", "matchesPlaybackInfo", "isTvPlayer"))
            assertTrue(guard, guard in screen)
        val panel = source("player/PlaybackMeterPanel")
        for (guard in listOf("Lifecycle.State.RESUMED", "finally", "sampler.close()", "focusable()",
            "mergeDescendants = true", "heading()", "currentThermalStatus"))
            assertTrue(guard, guard in panel)
        for (unsafe in listOf("rememberSaveable", "SharedPreferences", "Log.", "DataStore", "playable.url", "LinkSpeedProbe"))
            assertFalse(unsafe, unsafe in panel)
    }

    @Test fun inputIsBoundToThePhysicalLoadAndTheFrameCallbackHasARelease() {
        val exo = source("player/ExoPlayerEngine")
        assertTrue("setVideoFrameMetadataListener" in exo && "clearVideoFrameMetadataListener" in exo)
        val meter = exo.substringAfter("override fun openPlaybackMeter(").substringBefore("override suspend fun readPlaybackInfo(")
        for (guard in listOf("canControlPlayback()", "activeInputFormats()", "seekRevision", "currentPeriodIndex"))
            assertTrue(guard, guard in meter)
        assertFalse("bitrateEstimate" in meter)
        val sidecar = exo.substringAfter("private fun createExternalSubtitleSources(").substringBefore("private fun mergeMediaSources(")
        assertFalse("metered" in sidecar)
        val native = source("player/mpv/MpvPlayer", "full").substringAfter("override fun openPlaybackMeter(")
            .substringBefore("override suspend fun readPlaybackInfo(")
        for (guard in listOf("Dispatchers.IO", "metadataLoadIdentity.capture", "metadataLoadIdentity.accepts", "seekRevision"))
            assertTrue(guard, guard in native)
    }

    @Test fun successfulLocalWritesFeedAllThreeExistingMonitors() {
        val worker = source("downloads/DownloadWorker")
        for (count in listOf("read", "count"))
            assertTrue("activity?.received(android.os.SystemClock.elapsedRealtime(), $count)" in worker)
        val line = source("ui/components/TransferStatus").substringAfter("fun activeDownloadLine(")
        assertTrue("attempt.writtenBytes" in line && "playback_meter_write" in line)
        assertFalse("bytesPerSecond" in line)
        for (screen in listOf("ui/screens/DownloadsScreen", "ui/screens/DownloadQueueScreen", "ui/tv/TvDownloadsScreen"))
            assertTrue(screen, "activeDownloadLine(record)" in source(screen))
    }

    @Test fun localisedUnitsAndAccessibilityAreAvailableInBothCatalogues() {
        fun names(locale: String): Map<String, List<String>> {
            val file = File("src/main/res/$locale/strings_playback_meter.xml")
            val tags = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(file).getElementsByTagName("string")
            return (0 until tags.length).associate {
                val row = tags.item(it) as org.w3c.dom.Element
                assertTrue(row.textContent.isNotBlank())
                row.getAttribute("name") to Regex("%[1-9]\\$[+.0-9]*[a-z]").findAll(row.textContent).map { it.value }.sorted().toList()
            }
        }
        val names = names("values")
        assertEquals(names, names("values-ru"))
        for (key in listOf("start", "stop", "range", "buffer", "input", "pacing", "thermal", "write"))
            assertTrue(key, "playback_meter_$key" in names)
    }
}

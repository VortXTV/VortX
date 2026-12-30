package com.vortx.android.player.warm

import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** Where Android captures, adopts and falls back from the binge final transport (source contract). */
class PreparedTransportWiringContractTest {
    private fun source(path: String) = File(path).readText()

    @Test
    fun `the prepared value captures with the engine identity and the handoff adopts it behind the switch`() {
        val slot = source("src/main/kotlin/com/vortx/android/ui/viewmodel/PreparedEpisodeSlot.kt")
        assertTrue(slot.contains("PreparedTransportProbe.probe(") && slot.contains("PreparedTransportPolicy.capture("))
        assertTrue(slot.contains("PreparedTransportPolicy.probes(playable)"))
        assertTrue(slot.contains("val transport: PreparedTransport?"))
        val detail = source("src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt")
        assertTrue(detail.contains("PreparedTransportPolicy.adoptedUrl(claimed.transport, target.id, prepared.playable.url,"))
        assertTrue(detail.contains("RemoteConfig.isFeatureOn(PreparedTransportPolicy.REMOTE_CONFIG_KEY,"))
        assertTrue(detail.contains("transportUrl = adoptedTransport"))
        assertTrue(detail.contains("MpvEngineFactory.transportUserAgent"))
    }

    @Test
    fun `libmpv opens the final url, says so, and reopens the add-on link once`() {
        val mpv = source("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt")
        assertTrue(mpv.contains("mpv.loadFileWithEntryID(target, playable.episodeOpeningLanguage())"))
        assertTrue(mpv.contains("finalTransportFallback.arm(loadGeneration)"))
        assertTrue(mpv.contains("finalTransportFallback.takeFallback("))
        assertTrue(mpv.contains("load(origin.copy(transportUrl = null))"))
        val screen = source("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt")
        assertTrue(screen.contains("BingeHandoffTrace.recorder.bind(replacement.playable.url,"))
        assertTrue(screen.contains("BingeHandoffTransport.FINAL else BingeHandoffTransport.ADDON"))
    }

    @Test
    fun `the play flavor has no libmpv and probes with the agent Media3 sends`() {
        val play = source("src/play/kotlin/com/vortx/android/player/MpvEngineFactory.kt")
        assertTrue(play.contains("val transportUserAgent: String?"))
        assertTrue(play.contains("System.getProperty(\"http.agent\")"))
        assertTrue(play.contains("fun create(context: Context): PlayerEngine? = null"))
    }
}

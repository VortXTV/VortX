package com.vortx.android.player

import com.vortx.android.model.Playable
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The binge final transport on Media3 (Part B on Android ExoPlayer): a prepared next episode opens the final media
 * URL its probe captured, with exactly the identity the probe sent, and reopens the add-on link once when that
 * URL fails before anything played.
 */
class ExoFinalTransportTest {
    private val agent = "VortX-test-agent/1"
    private val next = Playable("https://debrid.invalid/e17.mkv", "E17", transportUrl = "https://cdn.invalid/e17.mkv")
    private val exo = File("src/main/kotlin/com/vortx/android/player/ExoPlayerEngine.kt").readText()

    @Test fun `a headerless prepared link opens its final URL with the capture identity`() {
        assertEquals("https://cdn.invalid/e17.mkv", media3TransportTarget(next, agent))
    }

    @Test fun `anything the probe did not stand in for keeps the add-on link`() {
        assertNull("no capture identity on this build", media3TransportTarget(next, null))
        assertNull(media3TransportTarget(next, " "))
        assertNull(media3TransportTarget(next.copy(transportUrl = null), agent))
        assertNull(media3TransportTarget(next.copy(transportUrl = " "), agent))
        assertNull("add-on headers", media3TransportTarget(next.copy(headers = mapOf("Referer" to "https://a.invalid")), agent))
        assertNull("a bound agent", media3TransportTarget(next.copy(userAgent = "Other/1"), agent))
        assertNull("community transport", media3TransportTarget(next.copy(communityJsTransport = true), agent))
        assertNull("separate audio", media3TransportTarget(next.copy(audioUrl = "https://a.invalid/a.m4a"), agent))
        assertNull(media3TransportTarget(next.copy(isTrailer = true), agent))
    }

    @Test fun `the load opens the target with the capture identity and arms one add-on fallback`() {
        val load = exo.substringAfter("private fun load(playable: Playable, playWhenReady: Boolean")
            .substringBefore("private fun createExternalSubtitleSources(")
        assertTrue(load.contains("val transport = media3TransportTarget(playable, MpvEngineFactory.transportUserAgent)"))
        assertTrue(load.contains("media3DataSourceFactory(transport ?: playable.url"))
        assertTrue(load.contains("if (transport != null) MpvEngineFactory.transportUserAgent else trailerUa"))
        assertTrue(load.contains(".setUri(transport ?: playable.url)"))
        assertTrue(load.contains("transportOrigin = playable.takeIf { transport != null }"))
        assertTrue(load.contains("if (transport != null) transportFallback.arm(metadataLoad) else transportFallback.clear()"))
        assertTrue(exo.contains("override fun opensFinalTransport(playable: Playable): Boolean ="))
    }

    @Test fun `a final URL that fails before anything played reopens the add-on link once, never shown as an error`() {
        val error = exo.substringAfter("override fun onPlayerError(error: PlaybackException) {").substringBefore("\n        }\n")
        val fallback = error.indexOf("transportFallback.takeFallback(")
        assertTrue(fallback >= 0)
        assertTrue("before the error is published", fallback < error.indexOf("withPlaybackError()"))
        assertTrue(error.contains("_state.value.startupEvidence != PlaybackStartupEvidence.AWAITING"))
        assertTrue(error.contains("origin === lastPlayable && failedLoad != null && displayMediaGeneration() != null"))
        assertTrue(error.contains("NextVideoPlayback.permitsOpen(origin)"))
        assertTrue(error.contains("load(origin.copy(transportUrl = null), playWhenReady = player.playWhenReady,"))
        assertTrue(error.contains("remountPositionMs = _state.value.seekTargetMs, retryOrigin = origin"))
        assertTrue(error.indexOf("sidecarIdentities.reset()") in fallback until error.indexOf("load(origin.copy("))
        assertTrue(error.contains("DiagnosticsLog.log(\"binge\", \"final transport open failed; reopening the add-on link\")"))
    }

    @Test fun `the play flavor probes with the agent Media3 sends`() {
        val play = File("src/play/kotlin/com/vortx/android/player/MpvEngineFactory.kt").readText()
        assertTrue(play.contains("System.getProperty(\"http.agent\")"))
    }
}

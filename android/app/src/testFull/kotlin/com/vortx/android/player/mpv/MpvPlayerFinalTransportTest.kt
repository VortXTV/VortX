package com.vortx.android.player.mpv

import com.vortx.android.model.Playable
import com.vortx.android.player.MpvEngineFactory
import org.junit.Assert.assertEquals
import org.junit.Test

/** libmpv opens a prepared final URL only for a headerless link, and probes with its own identity. */
class MpvPlayerFinalTransportTest {
    private val prepared = Playable(url = "https://addon.example/resolve/e2", title = "E2",
        transportUrl = "https://cdn.example/media/e2.mkv?token=secret")

    @Test
    fun `a headerless prepared value opens its final url`() {
        assertEquals("https://cdn.example/media/e2.mkv?token=secret", MpvPlayer.loadTarget(prepared))
    }

    @Test
    fun `every other value opens the add-on link`() {
        assertEquals(prepared.url, MpvPlayer.loadTarget(prepared.copy(transportUrl = null)))
        assertEquals(prepared.url, MpvPlayer.loadTarget(prepared.copy(headers = mapOf("Referer" to "https://x.example"))))
        assertEquals(prepared.url, MpvPlayer.loadTarget(prepared.copy(userAgent = "Bound-Trailer-UA")))
        assertEquals(prepared.url, MpvPlayer.loadTarget(prepared.copy(transportUrl = " ")))
    }

    @Test
    fun `the full flavor probes with the user agent libmpv sends`() {
        assertEquals(MpvConfig.USER_AGENT, MpvEngineFactory.transportUserAgent)
        assertEquals(listOf("http-header-fields" to "", "user-agent" to MpvEngineFactory.transportUserAgent),
            MpvPlayer.streamHttpPropertyWrites(prepared))
    }
}

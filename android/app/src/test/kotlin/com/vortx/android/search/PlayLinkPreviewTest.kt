package com.vortx.android.search

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PlayLinkPreviewTest {
    @Test fun phoneMagnetPreviewUsesThePlayParserAndDoesNotExposeTheLink() {
        val hash = "A".repeat(40)
        val link = "MAGNET:?xt=no&xt=urn%3Abtih%3A$hash&dn=private%26name&tr=https://tracker.invalid/private"
        assertNull(playLinkPreview("  ", false))
        assertEquals(ParsedMagnet(hash.lowercase(), "private&name"), parseMagnet(link))
        assertEquals("Magnet link · Debrid or peer streaming · Cache unknown", playLinkPreview(" $link\n", false))
        assertEquals("Magnet links are turned off. Use a direct or debrid http(s) link.", playLinkPreview(link, true))
        assertEquals("0".repeat(40), parseMagnet("magnet:?xt=urn:btih:" + "A".repeat(32))?.infoHash)
        for (invalid in listOf("magnet:", "magnet:?xt=%", "magnet:?xt=no#&xt=urn:btih:$hash", "magnet:?dn=a%26xt=urn:btih:$hash")) {
            assertEquals("That magnet link has no usable info hash.", playLinkPreview(invalid, false))
        }
    }

    @Test fun tvNeverAdvertisesPhoneOnlyRoutes() {
        assertNull(tvPlayLinkPreview(""))
        assertNull(tvPlayLinkPreview("example.invalid/play"))
        assertFalse(tvDirectLink("magnet:?xt=urn:btih:" + "a".repeat(40)))
        assertEquals("Magnet link · TV needs a direct HTTP or HTTPS link", tvPlayLinkPreview("magnet:?xt=private"))
        assertTrue(tvDirectLink("HTTP://example.invalid/play"))
        assertEquals("Direct link · HTTP", tvPlayLinkPreview("HTTP://example.invalid/play"))
        assertEquals("Direct link · HLS", tvPlayLinkPreview("https://example.invalid/private.M3U8?token=secret"))
        assertEquals("Torrent file · Opens as a direct link · Cache unknown",
            tvPlayLinkPreview("https://example.invalid/file.TORRENT?token=secret"))
    }

    @Test fun providerLabelsUseOnlyTheHostAndNeverAssumeACacheHit() {
        for ((host, service) in listOf("REAL-DEBRID.com" to "Real-Debrid", "alldebrid.com" to "AllDebrid",
            "cdn.premiumize.me" to "Premiumize", "stream.torbox.app" to "TorBox")) {
            assertEquals("Direct link · $service · Cache unknown", tvPlayLinkPreview("https://$host/private?key=secret#secret"))
        }
        for (host in listOf("eviltorbox.app", "torbox.app.invalid", "torbox.app@media.invalid")) {
            assertEquals("Direct link · HTTPS", tvPlayLinkPreview("https://$host/private?file=x.torrent"))
        }
    }

    @Test fun formsOnlyDescribeTheEditedValueBeforePlay() {
        fun read(path: String) = listOf("", "app/", "android/app/").map {
            File(it + "src/main/kotlin/com/vortx/android/" + path)
        }.first { it.isFile }.readText()
        val phone = read("ui/search/PlayLinkScreen.kt")
        val tv = read("ui/tv/TvDownloadsScreen.kt").substringAfter("internal fun TvPlayLinkSheet(")
        assertTrue(phone.contains("remember(input, directLinksOnly) { playLinkPreview(input, directLinksOnly) }"))
        assertTrue(phone.contains("when (val target = classifyPlayLink(input, directLinksOnly))"))
        assertTrue(phone.contains("onValueChange = { input = it; status = null }"))
        assertTrue(tv.contains("remember(trimmed) { tvPlayLinkPreview(trimmed) }"))
        assertTrue(tv.contains("val isHttp = tvDirectLink(trimmed)"))
        assertTrue(tv.contains("onValueChange = { url = it; error = null }"))
        for (form in listOf(phone, tv)) assertTrue(form.contains("Text(preview, style = VortXTheme.type.label"))
        val previews = read("search/PlayLinkParsing.kt").substringAfter("internal fun playLinkPreview(")
        for (forbidden in listOf("resolveMagnet(", "resolveDirectLink(", "captureProviderGesture", "Clipboard", "onPlay(", "Log.")) {
            assertFalse(previews.contains(forbidden))
        }
    }
}

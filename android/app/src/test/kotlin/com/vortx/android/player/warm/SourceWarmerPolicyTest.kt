package com.vortx.android.player.warm

import com.vortx.android.model.StreamSource
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * Coverage for [SourceWarmer.warmTargetUrl], the direct/HTTP-only eligibility policy. The rule keeps the
 * warmer from ever touching a debrid, torrent, or usenet source on focus, so this pins that boundary.
 */
class SourceWarmerPolicyTest {

    private fun source(
        url: String? = null,
        isTorrent: Boolean = false,
        isMediaServer: Boolean = false,
        nzbUrl: String? = null,
        ytId: String? = null,
    ) = StreamSource(
        id = "s",
        addon = "a",
        title = "t",
        isTorrent = isTorrent,
        isMediaServer = isMediaServer,
        url = url,
        nzbUrl = nzbUrl,
        ytId = ytId,
    )

    @Test
    fun `a file suffix does not prove a media origin`() {
        val url = "https://cdn.example.com/movie.mkv"
        assertNull(SourceWarmer.warmTargetUrl(source(url = url)))
    }

    @Test
    fun `a torrent is never warmed`() {
        assertNull(SourceWarmer.warmTargetUrl(source(url = "https://cdn.example.com/x.mkv", isTorrent = true)))
    }

    @Test
    fun `a usenet source (nzb, no url) is never warmed`() {
        assertNull(SourceWarmer.warmTargetUrl(source(nzbUrl = "https://host/x.nzb")))
    }

    @Test
    fun `a known debrid host is never warmed`() {
        assertNull(SourceWarmer.warmTargetUrl(source(url = "https://real-debrid.com/d/ABC123")))
        assertNull(SourceWarmer.warmTargetUrl(source(url = "https://x.alldebrid.com/dl/abc")))
        assertNull(SourceWarmer.warmTargetUrl(source(url = "https://store.torbox.app/file")))
    }

    @Test
    fun `a media-server flag does not prove a media origin`() {
        val url = "https://real-debrid.com/looks-debrid-but-is-media-server"
        assertNull(SourceWarmer.warmTargetUrl(source(url = url, isMediaServer = true)))
    }

    @Test
    fun `a non-http url (magnet) is never warmed`() {
        assertNull(SourceWarmer.warmTargetUrl(source(url = "magnet:?xt=urn:btih:deadbeef")))
    }

    @Test
    fun `a youtube-trailer source is never warmed`() {
        assertNull(SourceWarmer.warmTargetUrl(source(ytId = "abc123")))
    }

    @Test
    fun `settings cannot turn an unproven source into an authorized media request`() {
        val direct = source(url = "https://origin.invalid/video.mkv")
        val rows = listOf(direct, direct.copy(infoHash = "a".repeat(40)), direct.copy(fileIdx = 0),
            direct.copy(nzbUrl = "hidden"), direct.copy(nzbUrls = listOf("mirror")), direct.copy(ytId = "clip"),
            direct.copy(externalUrl = "external"), direct.copy(communityJsTransport = true),
            direct.copy(url = "https://origin.invalid/token?access=fixture", isMediaServer = true),
            direct.copy(requestHeaders = mapOf("X-Fixture" to "inert")), direct.copy(url = "https://origin.invalid/opaque"),
            direct.copy(url = "https://origin.invalid/resolve/real-debrid"), direct.copy(usenetKnownHash = "hash"),
            direct.copy(usenetServers = listOf("server")), direct.copy(fileMustInclude = "file"))
        var reads = 0
        repeat(100) { focus ->
            val row = rows[focus % rows.size]
            for (enabled in listOf(false, true)) {
                if (enabled && SourceWarmer.warmTargetUrl(row) != null) reads++
            }
        }
        assertEquals(0, reads)
    }

    @Test
    fun `focus and both player shells deny speculative requests`() {
        fun sourceFile(file: String) = File("src/main/kotlin/com/vortx/android/$file.kt").readText()
        val warmer = sourceFile("player/warm/SourceWarmer")
        val opened = warmer.substringAfter("fun warmFromGroups(").substringBefore("\n    }")
        val allow = opened.indexOf("if (!canReadMediaBeforePlay")
        assertTrue("No rerank of every arriving source when early reads are off",
            allow >= 0 && allow < opened.indexOf("pickWarmUrl(groups)"))
        val cw = warmer.substringAfter("fun warmForContinueWatching(").substringBefore("\n    }")
        val gate = cw.indexOf("if (!canReadMediaBeforePlay || !isAllowed()) return")
        assertTrue(gate >= 0 && cw.indexOf("repo.streams(") > gate)
        assertTrue(warmer.contains("instanceFollowRedirects = false"))
        val detail = sourceFile("ui/viewmodel/DetailViewModel")
        val preparation = detail.substringAfter("suspend fun warmNextEpisode(").substringBefore("\n    }")
        assertTrue(preparation.contains("?.takeIf(SourceWarmer::canStageLocally)"))
        assertTrue(detail.contains("warmTorrent = { false }"))
        assertTrue(detail.contains("SourceWarmer.canReadMediaBeforePlay && finalTransportEnabled()"))
        val prefetch = detail.substringAfter("fun preparedNextForPrefetch(").substringBefore("\n    }")
        assertTrue(prefetch.contains("if (!SourceWarmer.canReadMediaBeforePlay) return null"))
        val rewarm = detail.substringAfter("suspend fun rewarmPreparedNextEpisode(").substringBefore("\n    }")
        assertTrue(rewarm.contains("if (!SourceWarmer.canReadMediaBeforePlay) return false"))
        val repository = sourceFile("engine/NativeCatalogRepository")
        val admission = repository.substringAfter("val authorization = context.poolAdmission()")
            .substringBefore("context.hoardPending =")
        assertTrue(admission.contains(
            "if (!serverUpdate && !context.prepared && target != null && authorization != null && " +
                "sourceIndex != null && rawGroups.isNotEmpty()) {"
        ))
    }
}

package com.vortx.android.downloads

import com.vortx.android.mediaserver.MediaServerConfig
import com.vortx.android.mediaserver.MediaServerHit
import com.vortx.android.mediaserver.MediaServerKind
import com.vortx.android.mediaserver.PlexDownloadPart
import java.util.UUID
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ServerVersionDownloadTest {
    private val group = "a".repeat(32)
    private val version = "b".repeat(32)
    private val viewer = "c".repeat(32)
    private val base = "https://media.invalid/tenant"
    private val config = MediaServerConfig(MediaServerKind.JELLYFIN, base, "fixture-secret", viewer,
        UUID.randomUUID(), "Fixture", emptyList())
    private val picked = ServerOriginalFile(group, "revision", 8, "mkv", null, null,
        source = version, count = 2, ticks = 12345678)

    private fun source(id: String) = JSONObject().put("Id", id).put("Size", 8).put("RunTimeTicks", 12345678)
        .put("Container", "mkv")
    private fun item(id: String, vararg files: JSONObject) = JSONObject().put("Id", id).put("Type", "Movie")
        .put("CanDownload", true).put("Etag", "revision").put("MediaSources", JSONArray(files.toList()))

    @Test fun jellyfinRequiresFreshGroupAndVersionGrantsBeforeAddressingThatVersionItem() {
        assertEquals(listOf(group, version), picked.verificationItems())
        val current = item(group, source(version), source(group))
        assertTrue(picked.matches(current))
        assertFalse(picked.matches(item(group, source(group), source(version).put("RequiresClosing", true))))
        assertFalse(picked.matches(current.put("MediaSourceCount", 3)))
        assertFalse(picked.matches(item(group, source(version), source(version.uppercase()))))
        assertFalse(picked.matches(item(group, source(group), source(version).put("RunTimeTicks", 12345679))))
        assertFalse(picked.matches(item(group, source(group), source(version).put("CanDownload", false))))
        assertFalse(picked.matches(item(group, source(group), source(version)).put("Etag", "changed")))
        val selected = item(version, source(version)).put("Etag", "own-revision")
        assertTrue(picked.matches(selected, version))
        assertFalse(picked.matches(selected.put("CanDownload", false), version))
        assertFalse(picked.matches(item(version, source(group)), version))
        assertFalse(picked.matches(item(group, source(version)), version))
        assertFalse(picked.matches(item(version, source(version)).put("Etag", JSONObject.NULL), version))
        assertNotEquals(picked.reference("viewer", config), picked.copy(source = group).reference("viewer", config))
        assertEquals(version, picked.verificationUrl(config, version).queryParameter("Ids"))
        val route = picked.request(config, 0)
        assertEquals("/tenant/Items/$version/Download", route.url.encodedPath)
        assertNull(route.url.query)
        assertNull(route.header("X-Emby-Token"))
        assertThrows(IllegalArgumentException::class.java) { picked.verificationUrl(config, viewer) }
    }

    @Test fun embyCannotUseAnItemDownloadToSelectBetweenVersions() {
        val emby = config.copy(kind = MediaServerKind.EMBY)
        val file = ServerOriginalFile("223", "revision", 8, "mkv", null, null, MediaServerKind.EMBY)
        assertTrue(file.matches(item("223", source("223"))))
        assertFalse(file.matches(item("223", source("223"), source("224"))))
        assertFalse(file.matches(item("223", source("223")).put("CanDownload", JSONObject.NULL)))
        assertEquals("/tenant/Users/$viewer/Items", file.verificationUrl(emby).encodedPath)
        val route = file.request(emby, 0)
        assertEquals("/tenant/Items/223/Download", route.url.encodedPath)
        assertEquals(config.apiKey, route.header("X-Emby-Token"))
        assertFalse(route.url.toString().contains(config.apiKey))
        assertThrows(IllegalArgumentException::class.java) { file.copy(source = "224").request(emby, 0) }
        assertThrows(IllegalArgumentException::class.java) { file.request(emby.copy(apiKey = "bad\r\nheader"), 0) }
    }

    private val plex = config.copy(kind = MediaServerKind.PLEX, userId = "")
    private val key = "/library/parts/102/1700000000/file.mkv"
    private val hit = MediaServerHit(MediaServerKind.PLEX, "1", "Movie", "movie", "mkv", 1080,
        "$base$key?X-Plex-Token=${config.apiKey}", config.id, "Fixture", 8, null,
        editionId = "52", partId = "102", mediaSourceCount = 2, durationMs = 9000)
    private val part = requireNotNull(PlexDownloadPart.selected(plex, hit))
    private val original = ServerOriginalFile("1", key, 8, "mkv", null, null, MediaServerKind.PLEX, "52", 2,
        plex = part)

    private fun media(id: Int, number: Int) = JSONObject().put("id", id).put("duration", 9000)
        .put("container", "mkv").put("Part", JSONArray().put(JSONObject().put("id", number)
            .put("key", "/library/parts/$number/1700000000/file.mkv").put("size", 8)))
    private fun movie(vararg rows: JSONObject) = JSONObject().put("ratingKey", "1").put("type", "movie")
        .put("Media", JSONArray(rows.toList()))

    @Test fun plexRevalidationRejectsPaddedAndContradictoryPartClaims() {
        fun sibling(id: String, path: String?) = media(51, 101).apply {
            getJSONArray("Part").getJSONObject(0).apply {
                put("id", id)
                if (path == null) remove("key") else put("key", path)
            }
        }
        assertTrue(original.matches(movie(media(52, 102), sibling("101", null))))
        assertFalse(original.matches(movie(media(52, 102), sibling("101", key))))
        assertFalse(original.matches(movie(media(52, 102), sibling("0102", null))))
        assertFalse(original.matches(movie(media(52, 102), sibling("101", key.replace("/102/", "/0102/")))))
    }

    @Test fun plexRevalidatesPartStampSizeMembershipAndMediaBeforeItCanAskForDownload() {
        assertTrue(original.matches(movie(media(52, 102), media(51, 101))))
        assertFalse(original.matches(movie(media(52, 102).put("canDownload", false), media(51, 101))))
        assertFalse(original.matches(movie(media(51, 101), media(52, 102)).put("type", "episode")))
        assertFalse(original.matches(movie(media(51, 102), media(52, 102))))
        assertFalse(original.matches(movie(media(52, 101), media(52, 102))))
        assertFalse(original.matches(movie(media(52, 102))))
        assertFalse(original.matches(movie(media(52, 102).put("partCount", 2), media(51, 101))))
        for ((field, wrong) in listOf("id" to 103, "size" to 9, "key" to key.replace("1700", "1800"),
            "duration" to 9001, "container" to "mp4", "exists" to false)) {
            val changed = media(52, 102)
            changed.getJSONArray("Part").getJSONObject(0).put(field, wrong)
            assertFalse(field, original.matches(movie(media(51, 101), changed)))
        }
        assertThrows(IllegalArgumentException::class.java) { original.request(plex.copy(baseUrl = "https://other.invalid"), 0) }
        assertEquals("$base/library/metadata/1", original.verificationUrl(plex).toString())
        for (bad in listOf("file.mp4", "file.mkv/other", "../file.mkv", "secret.mkv")) {
            assertNull(PlexDownloadPart.selected(plex, hit.copy(streamUrl = hit.streamUrl.replace("file.mkv", bad))))
        }
    }

    @Test fun plexPlaybackAndDeniedDownloadCanNeverOpenOrReplaceTheLocalFile() {
        val route = original.request(plex, 0)
        assertEquals("$base$key?download=1", route.url.toString())
        assertTrue(ServerDownloads.reserved(route.url.toString(), emptyMap()))
        assertEquals(config.apiKey, route.header("X-Plex-Token"))
        assertFalse(original.toString().contains(config.apiKey))
        assertFalse(original.oneOpen { true }.followRedirects)
        assertFalse(original.oneOpen { true }.followSslRedirects)
        assertThrows(IllegalArgumentException::class.java) { original.request(plex, 2) }
        fun reply(code: Int, request: Request = route) = Response.Builder().request(request)
            .protocol(Protocol.HTTP_1_1).message("fixture").code(code).header("Content-Length", "8")
            .header("Content-Type", "video/x-matroska").header("ETag", "\"strong\"").body("12345678".toResponseBody()).build()
        for (invalid in listOf(reply(403), reply(302), reply(206), reply(200, route.newBuilder().url("$base$key").build()),
            reply(200).newBuilder().addHeader("Content-Type", "text/html").build(),
            reply(200).newBuilder().header("Content-Length", "9").build(),
            reply(200).newBuilder().priorResponse(reply(302)).build())) {
            assertThrows(IllegalStateException::class.java) {
                original.copyResponse(invalid, 0, null, { true }, { fail("premature open") }) { _, _ -> fail("write") }
            }
        }
        var saved = 0
        original.copyResponse(reply(200), 0, null, { true }, { assertNull(it) }) { _, size -> saved += size }
        assertEquals(8, saved)
    }
}

package com.vortx.android.downloads

import com.vortx.android.mediaserver.recordingIndex
import com.vortx.android.model.DownloadState
import com.vortx.android.model.Episode
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackMetadata
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.PlayerState
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.nio.file.Files
import java.util.UUID
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Test

class OfflineHomeSaveTest {
    private val url = "https://media.invalid/videos/free-film.mp4"
    private val source = StreamSource("id", "Private provider", "link", url = url, nativePlaybackToken = "source")
    private val context = PlaybackContext(PlaybackContext.Owner("viewer", true), "tt1234567", "tt1234567", "movie",
        null, null, "Movie", "https://invalid.test/poster", PlaybackContext.Provenance(
            "Private provider", "malicious?token=secret", false, null, null), nativeSessionRevision = 8L)
    private val play = Playable(url, "untrusted", playbackContext = context, watchPartyVideoId = context.videoId,
        posterUrl = context.poster, mountIdentity = Any())
    private val state = PlayerState(durationMs = 3_600_000, metadata = PlaybackMetadata(1920, 1080),
        startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
    private val owner = ServerDownloads.digest("viewer", "account", "epoch")
    private val id = UUID.randomUUID().toString()
    private fun select(p: Playable = play, s: StreamSource = source, frame: PlayerState = state,
                       episodes: List<Episode> = emptyList()) = OfflineSource.select(p, s, "viewer", frame, episodes)

    private fun saved(source: OfflineSource) = Files.createTempDirectory("copy").toFile().let { folder ->
        try {
            val bytes = recordingIndex()
            val stage = folder.resolve("$id.mp4.reclaiming")
            stage.outputStream().use { check(source.copy(bytes.inputStream(), bytes.size.toLong(), { true }, it::write)) }
            requireNotNull(source.saved(id, owner, bytes.size.toLong(), stage))
        } finally { folder.deleteRecursively() }
    }

    @Test fun requireExactPresentedDirectPublicFileAndNeverAdoptAnotherSource() {
        assertNotNull(select())
        assertNotNull(select(frame = state.copy(startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)))
        for (row in listOf(source.copy(url = "$url?signature=a"), source.copy(isTorrent = true),
            source.copy(isMediaServer = true), source.copy(infoHash = "hash"), source.copy(requestHeaders = mapOf("X" to "v")),
            source.copy(nzbUrl = "nzb"), source.copy(fileMustInclude = "piece"), source.copy(communityJsTransport = true), source.copy(nativePlaybackToken = null),
            source.copy(externalUrl = url), source.copy(videoSize = Long.MAX_VALUE))) assertNull(select(s = row))
        for (p in listOf(play.copy(isTrailer = true), play.copy(isLive = true), play.copy(viaStreamingServer = true),
            play.copy(playbackContext = null), play.copy(watchPartyVideoId = "other"), play.copy(headers = mapOf("X" to "v")),
            play.copy(audioUrl = url), play.copy(transportUrl = url), play.copy(mountIdentity = null),
            play.copy(playbackContext = context.copy(owner = PlaybackContext.Owner("other", true))),
            play.copy(playbackContext = context.copy(title = "Visit https://private.invalid")),
            play.copy(playbackContext = context.copy(contentId = "other")),
            play.copy(playbackContext = context.copy(nativeSessionRevision = null)))) assertNull(select(p))
        for (value in listOf("http://media.invalid/a.mp4", "https://user:pass@media.invalid/a.mp4",
            "https://127.0.0.1/a.mp4", "https://[::1]/a.mp4", "https://localhost/a.mp4",
            "https://0x7f000001/a.mp4", "https://media.invalid/auth/token/a.mp4", "$url#secret", "$url?token=secret",
            "https://alldebrid.invalid/a.mp4", "https://media.invalid/api-key-secret/a.mp4",
            "https://cdn.invalid/rdeb/a.mp4", "https://media.invalid/token123/a.mp4",
            "https://local.internal/a.mp4", "https://media.invalid/some%2Fsecret.mp4", "https://media.invalid/file.m3u8", "file:///local.mp4",
            "https://media.invalid/0123456789abdef0123456789abcdef12345678/song.mp4")) {
            assertNull(value, select(play.copy(url = value), source.copy(url = value)))
        }
        for (frame in listOf(state.copy(hasEnded = true), state.copy(hasError = true), state.copy(durationMs = 0),
            state.copy(isBuffering = true), state.copy(startupEvidence = PlaybackStartupEvidence.AUDIO_ONLY),
            state.copy(startupEvidence = PlaybackStartupEvidence.AWAITING))) assertNull(select(frame = frame))
    }

    @Test fun titleMetadataCannotSmuggleOpaqueLocatorsOrCredentialLabelsIntoTheIndex() {
        for (title in listOf("Blob:opaque", "urn:btih:dummy", "Cookie: dummy", "Authorization: dummy",
            "Authorization : Basic dummy", "A clip • magnet:dummy", "Session-ID: dummy", "content:episode",
            "Eye token:abc", "https:opaque", "X-Plex-Token: dummy", "A clip • custom+protocol:abc")) {
            assertNull(title, select(play.copy(playbackContext = context.copy(title = title))))
        }
        assertNotNull(select(play.copy(playbackContext = context.copy(title = "Movie: A New Chapter"))))
    }

    @Test fun durableCopyRestoresTheExactEpisodeWithoutLocatorsOrRawProviderFields() {
        val episode = Episode("tt1234567:2:3", "Third", 2, 3, released = "2025-12-01")
        val series = context.copy(type = "series", videoId = episode.id, season = 2, episode = 3,
            hasExplicitSeason = true, hasExplicitEpisode = true)
        val value = play.copy(playbackContext = series, watchPartyVideoId = episode.id)
        assertNull(select(value))
        assertNull(select(value, episodes = listOf(episode.copy(episode = 4))))
        val picked = requireNotNull(select(value, episodes = listOf(episode)))
        val record = saved(picked)
        val encoded = DownloadStore.recordToJson(record)
        for (secret in listOf("https", "Private provider", "token", "untrusted", "secret", "malicious")) {
            assertFalse(encoded.toString().contains(secret))
        }
        val restored = requireNotNull(DownloadStore.recordFromJson(encoded))
        assertEquals(record, restored)
        assertEquals(episode.automaticReleaseAtMs, restored.episodeReleaseAtMs)
        assertEquals("1920 × 1080", restored.qualityText)
        assertEquals(episode.id, restored.videoId)
        assertTrue(OfflineSource.visible(restored, owner))
        assertFalse(OfflineSource.visible(restored, ServerDownloads.digest("other")))
        assertFalse(OfflineSource.visible(restored.copy(id = UUID.randomUUID().toString()), owner))
        val replacement = UUID.randomUUID().toString()
        assertFalse(OfflineSource.visible(restored.copy(id = replacement, localFilename = "$replacement.mp4"), owner))
        assertFalse(OfflineSource.visible(restored.copy(bytesDone = 101, bytesTotal = 101), owner))
        assertFalse(OfflineSource.visible(restored.copy(serverOriginal = restored.serverOriginal!!.copy(playerDurationMs = 1)), owner))
        assertFalse(OfflineSource.visible(restored.copy(bytesTotal = 101), owner))
        assertFalse(OfflineSource.visible(restored.copy(state = DownloadState.PAUSED), owner))
        assertFalse(OfflineSource.visible(restored.copy(headers = mapOf("Cookie" to "abc")), owner))
        assertFalse(OfflineSource.visible(restored.copy(videoId = "tt1234567:2:4"), owner))
        assertEquals(3_600_000L, OfflineSource.duration(restored))
        assertFalse(ServerDownloads.visible(requireNotNull(DownloadStore.recordFromJson(encoded.removeOwner())), owner))
    }

    private fun org.json.JSONObject.removeOwner() = apply { remove("serverOriginal") }

    @Test fun runtimeAndRemainingTimeUseThisVerifiedFileAndItsLocalHistory() {
        val record = saved(requireNotNull(select()))
        fun estimate(offset: Long?, duration: Long = state.durationMs): Long? {
            val playback = org.json.JSONObject()
            if (offset != null) playback.put("continueWatching", org.json.JSONArray().put(org.json.JSONObject()
                .put("type", "movie").put("metaId", record.contentId).put("videoId", record.videoId)
                .put("updatedAt", 100L).put("durationMs", duration).put("offsetMs", offset)))
            return com.vortx.android.engine.NativeFinishTime(playback, org.json.JSONObject())
                .downloads(listOf(record)) { error("no network or artwork") }[record]?.remainingMs
        }
        assertEquals(3_600_000L, estimate(null))
        assertEquals(2_400_000L, estimate(1_200_000L))
        assertEquals(3_600_000L, estimate(3_599_000L))
        assertNull(estimate(300_000L, duration = 900_000))
        assertEquals(1_200_000L, OfflineSource.resume(record, estimate(1_200_000L)))
        assertEquals(0L, OfflineSource.resume(record, estimate(300_000L, duration = 900_000)))
        assertEquals(0L, OfflineSource.resume(record, -10L))
        assertEquals(0L, OfflineSource.resume(record, Long.MAX_VALUE))
    }

    @Test fun theOwnerGrantSurvivesRestartButNeverTenantRelinkOrProfileReuse() {
        val store = mutableMapOf<String, String>()
        val key = OfflineOwnerKeys.slot("account", 1, "viewer")
        fun open(binding: String = "binding", create: Boolean = false) =
            OfflineOwnerKeys.open(key, binding, create, store::get) { k, value -> store[k] = value; true }
        assertNull(open())
        assertNull(OfflineOwnerKeys.open(key, "binding", true, store::get) { _, _ -> false })
        val original = requireNotNull(open(create = true))
        assertEquals(original, open())
        assertNotEquals(original, open("relinked"))
        assertNotEquals(key, OfflineOwnerKeys.slot("another", 1, "viewer"))
        assertNotEquals(key, OfflineOwnerKeys.slot("account", 2, "viewer"))
        val other = OfflineOwnerKeys.slot("account", 1, "other")
        store[other] = "safe"
        OfflineOwnerKeys.retired(store.keys, "account", 1, setOf("other")).forEach { store.remove(it) }
        assertTrue(other in store)
        assertNull(open())
        assertNotEquals(original, open(create = true))
    }

    @Test fun rejectRedirectsMissingLengthsAndUnexpectedHeadersBeforeWriting() {
        val bytes = recordingIndex()
        val picked = requireNotNull(select())
        fun reply(code: Int, vararg headers: Pair<String, String>): Response = Response.Builder()
            .request(Request.Builder().url(url).build()).protocol(Protocol.HTTP_1_1).message("fixture").code(code)
            .body(bytes.toResponseBody()).apply { for ((key, value) in headers) addHeader(key, value) }.build()
        val length = "Content-Length" to bytes.size.toString()
        val mime = "Content-Type" to "video/mp4"
        assertEquals(bytes.size.toLong(), picked.length(reply(200, length, mime)))
        for (response in listOf(reply(200, mime), reply(302, mime, length), reply(206, mime, length),
            reply(200, mime, length, length), reply(200, mime, length, "Set-Cookie" to "x"),
            reply(200, mime, length, "Content-Range" to "bytes 0-2/3"), reply(200, mime, length, "Content-Encoding" to "gzip"),
            reply(200, length, "Content-Type" to "application/xml"))) assertNull(picked.length(response))
        assertNull(select(s = source.copy(videoSize = bytes.size + 1L))?.length(reply(200, length, mime)))
    }

    @Test fun onlyACompleteClearContainerMayReachTheCommitGate() {
        val bytes = recordingIndex()
        val picked = requireNotNull(select())
        val output = ByteArrayOutputStream()
        fun send(value: ByteArray, declared: Long = value.size.toLong(), current: () -> Boolean = { true }): Boolean {
            output.reset()
            return picked.copy(value.inputStream(), declared, current, output::write)
        }
        assertTrue(send(bytes))
        assertArrayEquals(bytes, output.toByteArray())
        assertFalse(send(recordingIndex(video = "encv")))
        assertEquals(0, output.size())
        assertFalse(send(recordingIndex(extra = "sinf")))
        assertFalse(send(recordingIndex(external = true)))
        assertFalse(send("playlist".toByteArray()))
        assertFalse(send(bytes.copyOf(bytes.size - 1), bytes.size.toLong()))
        assertFalse(send(bytes + byteArrayOf(1), bytes.size.toLong()))
        assertFalse(send(bytes) { false })
        assertFalse(picked.copy(bytes.inputStream(), bytes.size.toLong(), { true }) { _, _, _ -> throw IOException("full") })
    }

    @Test fun restartRejectsAReplacementEvenAtTheOriginalSizeAndTimestamp() {
        val dir = Files.createTempDirectory("offline-replaced").toFile()
        try {
            val bytes = recordingIndex()
            val file = dir.resolve("$id.mp4")
            val staged = dir.resolve(file.name + ".reclaiming")
            staged.writeBytes(bytes)
            val picked = requireNotNull(select())
            val row = requireNotNull(picked.saved(id, owner, bytes.size.toLong(), staged))
            assertNull(OfflineSource.duration(picked.plan(id, owner, bytes.size.toLong())))
            val restored = requireNotNull(DownloadStore.recordFromJson(DownloadStore.recordToJson(row)))
            Files.move(staged.toPath(), file.toPath())
            val stamp = Files.getLastModifiedTime(file.toPath())
            fun inventory() = DownloadStore.offlineInventory(listOf(restored), dir, listOf(restored), owner, null)
            assertEquals(bytes.size.toLong(), inventory().bytes)
            assertTrue(DownloadStore.matchesCompletedMedia(restored, file))
            // An in-place overwrite can retain both the inode and timestamp.
            file.writeBytes(ByteArray(bytes.size))
            Files.setLastModifiedTime(file.toPath(), stamp)
            assertFalse(OfflineFile.matches(restored, file))
            Files.move(file.toPath(), dir.resolve("old.mp4").toPath())
            // A replacement can even have the exact original contents but is not ours to delete.
            file.writeBytes(bytes)
            Files.setLastModifiedTime(file.toPath(), stamp)
            assertEquals(0L, inventory().bytes)
            assertFalse(DownloadStore.matchesCompletedMedia(restored, file))
            assertTrue(file.exists())
        } finally { dir.deleteRecursively() }
    }

    @Test fun diskInventoryUsesOnlyCurrentValidatedFileBytesAndNeverInventsFreeSpace() {
        val dir = Files.createTempDirectory("local-inventory").toFile()
        try {
            val file = dir.resolve("$id.mp4")
            val bytes = recordingIndex()
            file.writeBytes(bytes)
            val row = requireNotNull(requireNotNull(select()).saved(id, owner, bytes.size.toLong(), file))
            val missing = row.copy(id = UUID.randomUUID().toString())
            val inventory = DownloadStore.offlineInventory(listOf(row, missing), dir, listOf(row), owner, null) { error("no space") }
            assertEquals(mapOf(row to bytes.size.toLong()), inventory.sizes)
            assertEquals(bytes.size.toLong(), inventory.bytes)
            assertNull(inventory.free)
            val changed = row.copy(addedAt = row.addedAt + 1)
            assertEquals(0L, DownloadStore.offlineInventory(listOf(row), dir, listOf(changed), owner, null) { 10 }.bytes)
            assertEquals(0L, DownloadStore.offlineInventory(listOf(row), dir, listOf(row), null, null) { 10 }.bytes)
        } finally { dir.deleteRecursively() }
    }
}

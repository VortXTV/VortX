package com.vortx.android.downloads

import com.vortx.android.mediaserver.MediaServerConfig
import com.vortx.android.mediaserver.MediaServerKind
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.Episode
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.UUID
import kotlinx.coroutines.runBlocking
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ServerOriginalDownloadTest {
    private val item = "e2000000000000000000000000000001"
    private val user = "f1000000000000000000000000000002"
    private val config = MediaServerConfig(MediaServerKind.JELLYFIN, "https://media.invalid/box", "fixture-secret",
        user, UUID.randomUUID(), "Fixture", emptyList())
    private val file = ServerOriginalFile(item, "version1", 8, "mkv", 1, 2)
    private val owner = ServerDownloads.owner("account1", "viewer")
    private val ref = file.reference(owner, config)
    private val row = DownloadRecord(contentId = "tt1", videoId = "tt1:1:2", name = "Fixture", type = "series",
        season = 1, episode = 2, remoteURL = ServerDownloads.MARKER, serverOriginal = ref, bytesTotal = 8,
        localFilename = "00000000-0000-0000-0000-000000000000.mkv", id = "00000000-0000-0000-0000-000000000000",
        state = DownloadState.PAUSED)

    @Test fun recoveredCopiesRetainTheSelectedEpisodesReleaseWithoutTheRawLabel() {
        val now = java.time.Instant.parse("2027-02-03T00:00:00Z").toEpochMilli()
        val current = row.copy(videoId = "tt1:1:1", episode = 1).playbackContext(PlaybackContext.Owner("viewer", true))
        for (date in listOf("2027-02-03", "TBA", null)) {
            val episode = Episode("tt1:1:2", "Two", 1, 2, released = date)
            val recovered = recoveredDownloadRecord("Fixture", row.contentId, episode, owner,
                row.id, "mkv", 16, "a".repeat(64))
            assertTrue(ServerDownloads.recovered(recovered))
            val encoded = DownloadStore.recordToJson(recovered)
            if (date != null) assertFalse(encoded.toString().contains(date))
            val restored = requireNotNull(DownloadStore.recordFromJson(encoded))
            assertEquals(episode.id, restored.videoId)
            assertEquals(episode.automaticReleaseAtMs, restored.episodeReleaseAtMs)
            if (date != null) assertNull(immediateDownloadedSuccessor(current, listOf(restored), nowMs = now - 1))
            if (date != "TBA") assertEquals(restored, immediateDownloadedSuccessor(current, listOf(restored), nowMs = now))
        }
        assertEquals(500L, row.copy(episodeReleaseAtMs = 500).retainingRelease(null).episodeReleaseAtMs)
        assertEquals(500L, row.copy(episodeReleaseAtMs = 500).retainingRelease(200).episodeReleaseAtMs)
        assertEquals(500L, row.retainingRelease(500).episodeReleaseAtMs)
    }

    private fun fresh() = JSONObject().put("Id", item).put("CanDownload", true).put("Type", "Episode")
        .put("Etag", "version1").put("IndexNumber", 2).put("ParentIndexNumber", 1).put("PartCount", 1)
        .put("MediaSources", JSONArray().put(JSONObject().put("Id", item).put("Size", 8).put("Container", "mkv")))

    @Test fun unknownLengthCannotBypassServerOriginalVerification() {
        val media = java.nio.file.Files.createTempFile("download-server", ".mkv").toFile()
        try {
            val complete = row.copy(state = DownloadState.COMPLETED, bytesDone = 8)
            media.writeBytes(ByteArray(8))
            assertTrue(DownloadStore.matchesCompletedMedia(complete, media))
            assertFalse(DownloadStore.matchesCompletedMedia(complete.copy(bytesTotal = 0), media))
            media.writeBytes(ByteArray(7))
            assertFalse(DownloadStore.matchesCompletedMedia(complete, media))
        } finally {
            media.delete()
        }
    }

    @Test fun recoveryOnlyInitialisesATrustworthyEmptyDownloadDirectory() {
        val root = java.nio.file.Files.createTempDirectory("recovery-index").toFile()
        try {
            val missing = DownloadIndexHydration.Receipt.Missing
            val empty = emptyList<DownloadRecord>()
            assertFalse(DownloadStore.recoveryIndexReady(missing, empty, root) { false })
            assertFalse(DownloadStore.recoveryIndexReady(missing, listOf(row), root) { error("index lost") })
            assertFalse(DownloadStore.recoveryIndexReady(DownloadIndexHydration.Receipt.Unreadable, empty, root) {
                error("cannot overwrite")
            })
            assertTrue(DownloadStore.recoveryIndexReady(missing, empty, root) {
                File(root, "index.json").writeText("[]")
                true
            })
            val index = File(root, "index.json")
            val staged = File(root, row.localFilename + ".reclaiming").apply { writeBytes(byteArrayOf(1)) }
            val loaded = DownloadIndexHydration.read(index) { DownloadStore.decodeIndexRecords(it.readText()) }
            assertTrue(DownloadIndexHydration.authorizesArtifactRecovery(loaded))
            assertTrue(DownloadStore.recoveryIndexReady(loaded, empty, root) { error("already loaded") })
            assertFalse(DownloadStore.recoveryIndexReady(loaded, listOf(row), root) { error("diverged") })
            assertTrue(index.delete())
            assertFalse(DownloadStore.recoveryIndexReady(missing, empty, root) { error("preserve staging") })
            assertTrue(staged.exists())
        } finally { root.deleteRecursively() }
    }

    @Test fun completedRecoveryRetainsOnlyTheScopedLocalIdentityAndCannotBeRequeued() {
        val recovered = row.copy(remoteURL = ServerDownloads.RECOVERED, state = DownloadState.COMPLETED,
            bytesDone = row.bytesTotal, sourceName = "Recovered copy")
        assertTrue(ServerDownloads.recovered(recovered))
        val stored = DownloadStore.recordToJson(recovered.copy(poster = "https://example.invalid/private",
            taskIdentifier = 17, errorText = "private", retryNote = "private"))
        assertFalse(stored.toString().contains("private"))
        assertEquals(recovered, DownloadStore.recordFromJson(stored))
        assertTrue(ServerDownloads.visible(recovered, owner))
        assertFalse(ServerDownloads.visible(recovered, null))
        assertFalse(ServerDownloads.visible(recovered, ServerDownloads.owner("account1", "other")))
        assertFalse(DownloadReplacement.supports(recovered))
        assertTrue(ServerDownloads.reserved(recovered.remoteURL, null))
        for (bad in listOf(recovered.copy(state = DownloadState.QUEUED),
            recovered.copy(bytesDone = 1L), recovered.copy(transferGeneration = "stale"),
            recovered.copy(headers = mapOf("Authorization" to "private")), recovered.copy(serverOriginal = null))) {
            assertFalse(ServerDownloads.visible(bad, owner))
            assertFalse(ServerDownloads.visible(ServerDownloads.sanitize(bad), owner))
        }
    }

    @Test fun largeCompletedRepairsRoundTripWithoutGrantingAnyDownloadOrOtherViewerAccess() {
        for (bytes in listOf(8_388_609L, 3L shl 30, 16L shl 30)) {
            val copy = row.copy(remoteURL = ServerDownloads.RECOVERED, state = DownloadState.COMPLETED,
                bytesTotal = bytes, bytesDone = bytes, sourceName = "Recovered copy")
            val stored = DownloadStore.recordFromJson(JSONObject(DownloadStore.recordToJson(copy).toString()))
            assertEquals(copy, stored)
            assertTrue(ServerDownloads.visible(checkNotNull(stored), owner))
            assertFalse(ServerDownloads.visible(stored, ServerDownloads.owner("account1", "other")))
            assertFalse(ServerDownloads.visible(stored.copy(bytesDone = bytes - 1), owner))
            assertFalse(DownloadReplacement.supports(stored))
            val tooBig = (16L shl 30) + 1L
            assertFalse(ServerDownloads.recovered(stored.copy(bytesTotal = tooBig, bytesDone = tooBig)))
        }
    }

    @Test fun failedRollbackCannotAdmitAConflictOnRestartEvenWhenItHasTheRightLength() {
        for (mode in listOf("refused", "throws", "noMedia", "readback")) {
            val directory = java.nio.file.Files.createTempDirectory("repair-hydration").toFile()
            try {
                val recovered = row.copy(remoteURL = ServerDownloads.RECOVERED, state = DownloadState.COMPLETED,
                    bytesDone = row.bytesTotal, sourceName = "Recovered copy")
                val other = row.copy(id = "other", localFilename = "unrelated.mp4")
                val index = File(directory, "index.json")
                val media = File(directory, recovered.localFilename)
                val part = File(directory, recovered.localFilename + ".part")
                val staged = File(directory, recovered.localFilename + ".reclaiming").apply { writeText("verified") }
                var current = true
                var rollback = false
                val saved = RecoveryStaging.commit(staged, media, part, row.bytesTotal,
                    current = { current },
                    writeIndex = {
                        index.writeBytes(checkNotNull(DownloadStore.indexBytes(listOf(recovered))))
                        if (mode != "noMedia") media.writeText("conflict")
                        current = false
                        mode != "readback"
                    },
                    rollback = {
                        rollback = true
                        if (mode == "throws") error("restore failed")
                        false
                    })
                assertFalse(mode, saved)
                assertTrue(mode, rollback)
                assertTrue(mode, RecoveryStaging.pending(media))
                assertTrue(staged.delete())
                val reloaded = DownloadStore.decodeIndexRecords(index.readText())
                assertEquals(1, reloaded.size)
                assertEquals(listOf(other), DownloadStore.settledRecoveryRows(reloaded + other, directory))
                if (mode != "noMedia") assertEquals("conflict", media.readText())
            } finally {
                directory.deleteRecursively()
            }
        }
    }

    @Test fun videoRecoveryReservesItsHeadroomOnceAndOnlyForItsLiveGeneration() {
        val size = 3L shl 30
        val margin = 200L shl 20
        val demand = checkNotNull(com.vortx.android.usenet.RecoveryFiles.budget(size))
        val repair = row.copy(bytesDone = 0, bytesTotal = demand.admission)
        val transfer = row.copy(id = "still-active", transferGeneration = "active",
            state = DownloadState.DOWNLOADING, bytesDone = 1_000, bytesTotal = 2_000)
        val generations = mapOf(transfer.id to "active", repair.id to "private")
        val charged = mapOf("private" to demand.outstanding, "retired" to 999L)
        fun short(candidate: DownloadRecord, free: Long) = DownloadQueuePolicy.hasStorageShortfall(
            candidate, listOf(transfer), generations, emptySet(), charged, free, margin)
        val initial = 2 * size + margin + 1_000
        assertFalse(short(repair, initial))
        assertTrue(short(repair, initial - 1))
        for (written in listOf(0L, size / 2, size)) assertFalse(short(transfer, initial - written))
        assertTrue(short(transfer, initial - size - 1))
    }

    @Test fun freshReadProjectsBothTheOriginalValidatorAndExplicitDownloadPermission() {
        val url = file.verificationUrl(config)
        assertEquals("/box/Items", url.encodedPath)
        assertEquals(user, url.queryParameter("UserId"))
        assertEquals(item, url.queryParameter("Ids"))
        val fields = url.queryParameter("Fields")!!.split(',').toSet()
        val projected = fresh().put("PlayAccess", "Full")
        for (field in listOf("MediaSources", "Etag", "CanDownload", "PlayAccess")) {
            if (field !in fields) projected.remove(field)
        }
        assertTrue(file.matches(projected))
        assertTrue("PlayAccess" in fields)
        assertFalse(file.matches(projected.put("PlayAccess", "None")))
        assertThrows(IllegalArgumentException::class.java) {
            file.verificationUrl(config.copy(kind = MediaServerKind.EMBY))
        }
    }

    @Test fun permissionIsSeparateFromPlaybackAndOnlyAnExactSingleOriginalCanPass() {
        assertTrue(file.matches(fresh()))
        for (invalid in listOf(false, "true", 1, JSONObject.NULL, null)) {
            assertFalse(file.matches(fresh().put("CanDownload", invalid)))
        }
        for ((field, invalid) in mapOf("Id" to "different", "Type" to "Movie", "IndexNumber" to 3,
            "ParentIndexNumber" to 2, "Etag" to "version2", "PartCount" to 2, "IsFolder" to true)) {
            assertFalse(field, file.matches(fresh().put(field, invalid)))
        }
        for ((field, invalid) in mapOf("Id" to "other", "Size" to 9, "Container" to "mp4", "CanDownload" to false,
            "RequiresOpening" to true, "SupportsDirectPlay" to false)) {
            val data = fresh()
            data.getJSONArray("MediaSources").getJSONObject(0).put(field, invalid)
            assertFalse(field, file.matches(data))
        }
        val ambiguous = fresh()
        ambiguous.getJSONArray("MediaSources").put(JSONObject())
        assertFalse(file.matches(ambiguous))
        assertFalse(file.matches(fresh().put("AdditionalPartCount", 1)))
        assertFalse(file.matches(fresh().put("HasAdditionalParts", true)))
        val split = fresh()
        split.getJSONArray("MediaSources").getJSONObject(0).put("AdditionalParts", JSONArray().put("second"))
        assertFalse(file.matches(split))
    }

    @Test fun aPlaybackRowCannotLaunchGenericResolutionOrReachAnExistingTransfer() = runBlocking {
        val direct = StreamSource("row", "Fixture", "File", url = "https://other.invalid/file.mkv")
        val community = direct.copy(vortxProvider = "community-js:fixture", communityJsTransport = true)
        assertFalse(ServerDownloads.requiresConsent(community))
        for (source in listOf(direct.copy(isMediaServer = true), direct.copy(vortxProvider = config.id.toString()))) {
            val result = DownloadDiscovery.resolve(source, { listOf(StreamGroup("Fixture", listOf(source))) }, { true }) {
                fail("A server playback row must not be resolved for generic transfer")
                Result.success(Playable(direct.url!!, direct.title))
            }
            assertTrue(result?.isFailure == true)
            val denied = DownloadManager.download(source, "tt1", "tt1", "movie", "Movie", null, null, null,
                direct.url!!, null, null, requestHeaders = mapOf("Authorization" to "Fixture"))
            assertEquals(DownloadState.FAILED, denied.state)
            assertNull(DownloadStore.record(denied.id))
            assertNull(denied.headers)
            assertNotEquals(source.url, denied.remoteURL)
        }
    }

    @Test fun cutChoicesRemainIndividuallyManageableAndImplicitActionsCannotPickTheWrongOne() {
        val original = row.copy(state = DownloadState.COMPLETED)
        val other = original.copy(id = "other", serverOriginal = file.copy(version = "version2").reference(owner, config))
        val direct = original.copy(id = "direct", serverOriginal = null, remoteURL = "https://other.invalid/file.mkv")
        val choices = listOf(original, other, direct)
        val groups = DownloadStore.groupedDownloads(choices.map {
            it.copy(type = "movie", season = null, episode = null, videoId = it.contentId)
        })
        assertEquals(3, groups.size)
        assertTrue(groups.all { it.records.size == 1 })
        val current = row.copy(videoId = "tt1:1:1", episode = 1).playbackContext(PlaybackContext.Owner("viewer", true))
        assertNull(immediateDownloadedSuccessor(current, choices))
        assertNull(immediateDownloadedSuccessor(current, listOf(original, direct)))
        assertTrue(ServerDownloads.implicitCopies(listOf(original, other)).isEmpty())
        val movie = original.copy(type = "movie", season = null, episode = null, videoId = original.contentId)
        val alias = movie.copy(id = "alias", contentId = "tmdb:1", videoId = "tmdb:1", serverOriginal = null,
            remoteURL = "https://other.invalid/file.mkv")
        assertTrue(ServerDownloads.implicitCopies(listOf(movie, alias), sameTitle = true).isEmpty())
        assertEquals(listOf(movie, alias), ServerDownloads.implicitCopies(listOf(movie, alias)))
        val secondDirect = alias.copy(id = "another", contentId = "tt1", videoId = "tt1")
        assertEquals(listOf(secondDirect, alias), ServerDownloads.implicitCopies(listOf(secondDirect, alias), sameTitle = true))
        assertEquals(original, immediateDownloadedSuccessor(current, listOf(original)))
        assertEquals(direct, immediateDownloadedSuccessor(current, listOf(direct)))
        val failed = direct.copy(state = DownloadState.FAILED, localFilename = "direct.mkv")
        assertTrue(DownloadReplacement.onlyTarget(listOf(failed, original), failed))
        assertFalse(DownloadReplacement.onlyTarget(listOf(failed, original.copy(id = failed.id)), failed))
        assertFalse(DownloadReplacement.onlyTarget(listOf(failed, original.copy(localFilename = failed.localFilename)), failed))
        assertFalse(DownloadReplacement.onlyTarget(listOf(failed, other.copy(serverOriginal = null,
            remoteURL = "https://other.invalid/file.mkv")), failed))
    }

    @Test fun persistedReferenceIsOpaqueAndBoundToViewerServerAndVersionAcrossCredentialRotation() {
        assertEquals(ref, file.reference(owner, config.copy(apiKey = "rotated")))
        assertNotEquals(ref, file.reference(owner, config.copy(userId = "different")))
        assertNotEquals(ref, file.reference(owner, config.copy(baseUrl = "https://media.invalid/different")))
        assertNotEquals(ref, file.copy(version = "version2").reference(owner, config))
        assertNotEquals(ref, file.copy(bytes = 9).reference(owner, config))
        assertFalse(ServerDownloads.visible(row, ServerDownloads.owner("account2", "viewer")))
        assertFalse(ServerDownloads.visible(row, ServerDownloads.owner("account1", "other")))
        assertFalse(ServerDownloads.visible(row, null))
        assertTrue(ServerDownloads.visible(row, owner))
        val encoded = DownloadStore.recordToJson(row)
        for (privateValue in listOf("fixture-secret", "media.invalid", item, user, "version1", "account1", "viewer"))
            assertFalse(privateValue, encoded.toString().contains(privateValue))
        assertEquals(row, DownloadStore.decodeIndexRecords(JSONArray().put(encoded).toString()).single())
        assertFalse(DownloadManager.supportsRowRetry(row))
        assertFalse(DownloadReplacement.supports(row.copy(state = DownloadState.FAILED)))
        val malformed = DownloadStore.recordFromJson(encoded.put("serverOriginal", JSONObject.NULL))!!
        assertFalse(ServerDownloads.visible(malformed, owner))
        assertFalse(DownloadManager.supportsRowRetry(malformed))
    }

    @Test fun serverPlaybackHandlesAndLegacyCredentialsCannotBeReplayedByTheOrdinaryDownloader() {
        assertTrue(ServerDownloads.reserved("vortx-server://media/fixture", null))
        assertTrue(ServerDownloads.reserved("https://media.invalid/Videos/a/stream?api_key=fixture-secret", null))
        assertTrue(ServerDownloads.reserved("https://media.invalid/download", mapOf("Authorization" to "MediaBrowser Token=\"fixture-secret\"")))
        assertFalse(ServerDownloads.reserved("https://other.invalid/file.mkv?api_key=generic", mapOf("Authorization" to "Bearer generic")))
        val old = row.copy(serverOriginal = null, remoteURL = "vortx-server://media/fixture",
            headers = mapOf("X-Emby-Token" to "fixture-secret"), state = DownloadState.COMPLETED)
        val migrated = DownloadStore.recordFromJson(DownloadStore.recordToJson(old))!!
        assertEquals(DownloadState.COMPLETED, migrated.state)
        assertEquals(old.localFilename, migrated.localFilename)
        assertNull(migrated.headers)
        assertFalse(migrated.remoteURL.contains("media/fixture"))
        assertFalse(ServerDownloads.visible(migrated, owner))
        val fromDisk = DownloadStore.recordFromJson(DownloadStore.recordToJson(old)
            .put("remoteURL", "https://media.invalid/Videos/a/stream?api_key=fixture-secret")
            .put("headers", JSONObject().put("X-Emby-Token", "fixture-secret")))!!
        assertFalse(DownloadStore.recordToJson(fromDisk).toString().contains("fixture-secret"))
        assertEquals(old.id, fromDisk.id)
        val legacy = old.copy(remoteURL = "https://other.invalid/file.mkv", headers = mapOf("Referer" to "test"))
        val clean = DownloadStore.recordFromJson(DownloadStore.recordToJson(legacy))!!
        assertFalse(ServerDownloads.scoped(clean))
        assertEquals(legacy.copy(remoteURL = "vortx-local:completed", headers = null), clean)
    }

    @Test fun onlyFinishedOrdinaryRequestsAreForgottenIncludingOldIndexRows() {
        val source = row.copy(serverOriginal = null, remoteURL = "https://file.invalid/clip.mkv?sample=private-url",
            headers = mapOf("Referer" to "private-header"), representationETag = "private-tag",
            debridOwnerIdentity = "fixture", debridOwnerGeneration = 2L, isAtmos = true, isDolbyVision = false)
        for (state in DownloadState.entries.filterNot { it == DownloadState.COMPLETED }) {
            val unfinished = source.copy(state = state)
            val wire = DownloadStore.recordToJson(unfinished)
            assertEquals(unfinished, DownloadStore.decodeIndexRecords(JSONArray().put(wire).toString()).single())
        }
        val finished = source.copy(state = DownloadState.COMPLETED, bytesDone = source.bytesTotal)
        val expected = finished.copy(remoteURL = "vortx-local:completed", headers = null, representationETag = null)
        val encoded = DownloadStore.recordToJson(finished)
        assertFalse(encoded.toString().contains("private-"))
        assertEquals(expected, DownloadStore.decodeIndexRecords(JSONArray().put(encoded).toString()).single())
        val legacy = DownloadStore.recordToJson(source).put("state", "completed").put("bytesDone", source.bytesTotal)
        assertEquals(expected, DownloadStore.decodeIndexRecords(JSONArray().put(legacy).toString()).single())
        assertEquals(PeerDownload.MARKER, DownloadStore.recordFromJson(
            DownloadStore.recordToJson(finished.copy(remoteURL = PeerDownload.MARKER)))!!.remoteURL)
    }

    @Test fun libraryRequiresCurrentAdultBeforeGroupingAndChecksServerOwnerSeparately() {
        val shared = row.copy(serverOriginal = null, remoteURL = "vortx-local:completed", state = DownloadState.COMPLETED)
        val all = listOf(shared, row)
        var selected = true
        var allowed = true
        val policy = DownloadedPlaybackPolicy(false, emptySet(), DownloadedPolicyWitness { allowed })
        val adult = policy.readyViewer { selected }
        val restricted = policy.copy(restricted = true).readyViewer { selected }
        assertTrue(downloadLibraryRows(all, null, owner).isEmpty())
        assertTrue(downloadLibraryRows(all, restricted, owner).isEmpty())
        assertEquals(all, downloadLibraryRows(all, adult, owner))
        assertEquals(listOf(shared), downloadLibraryRows(all, adult, null))
        assertEquals(listOf(shared), downloadLibraryRows(all, adult, ServerDownloads.owner("fixture", "other")))
        selected = false
        assertTrue(downloadLibraryRows(all, adult, owner).isEmpty())
        selected = true
        allowed = false
        assertTrue(downloadLibraryRows(all, adult, owner).isEmpty())
    }

    private fun response(status: Int, tag: String?, bytes: String, range: String? = null): Response {
        val request = file.request(config, 0)
        return Response.Builder().request(request).protocol(Protocol.HTTP_1_1).message("fixture").code(status)
            .apply {
                tag?.let { header("ETag", it) }
                range?.let { header("Content-Range", it) }
                header("Content-Length", bytes.length.toString())
            }.body(bytes.toResponseBody()).build()
    }

    @Test fun dedicatedTransportNeverFallsBackToPlaybackOrRestartsOnRedirectOrStaleValidator() {
        val request = file.request(config, 4)
        assertEquals("/box/Items/$item/Download", request.url.encodedPath)
        assertNull(request.url.query)
        assertEquals(1, request.headers.values("Authorization").size)
        assertEquals("bytes=4-", request.header("Range"))
        assertThrows(IllegalArgumentException::class.java) { file.request(config.copy(kind = MediaServerKind.EMBY), 0) }
        assertThrows(IllegalArgumentException::class.java) { file.copy(item = "../other").request(config, 0) }
        assertThrows(IllegalArgumentException::class.java) {
            file.request(config.copy(baseUrl = "https://media.invalid/box/../other"), 0)
        }
        assertThrows(IllegalArgumentException::class.java) {
            file.request(config.copy(baseUrl = "https://media.invalid/box%2Fother"), 0)
        }
        val validator = ServerDownloads.validator("\"v1\"")
        assertNotNull(validator)
        assertNull(ServerDownloads.validator("W/\"v1\""))
        val saved = ByteArrayOutputStream().apply { write("abcd".toByteArray()) }
        for (reply in listOf(response(301, "\"v1\"", "efgh"), response(403, "\"v1\"", "efgh"),
            response(401, "\"v1\"", "efgh"), response(503, "\"v1\"", "efgh"),
            response(200, "\"v1\"", "abcdefgh"), response(206, "\"v2\"", "efgh", "bytes 4-7/8"),
            response(206, null, "efgh", "bytes 4-7/8"), response(206, "\"v1\"", "efgh", "bytes 3-6/8"),
            response(206, "\"v1\"", "efgh", "bytes 4-7/9"))) {
            assertThrows(IllegalStateException::class.java) {
                file.copyResponse(reply, 4, validator, { true }, { fail() }) { bytes, n -> saved.write(bytes, 0, n) }
            }
            assertEquals("abcd", saved.toString())
        }
        file.copyResponse(response(206, "\"v1\"", "efgh", "bytes 4-7/8"), 4, validator,
            { true }, { assertEquals(validator, it) }) { bytes, n -> saved.write(bytes, 0, n) }
        assertEquals("abcdefgh", saved.toString())
        var admitted = true
        assertThrows(IllegalStateException::class.java) {
            file.copyResponse(response(200, "\"v1\"", "abcdefgh"), 0, null, { admitted }, { admitted = false }) { _, _ -> fail() }
        }
        val restart = ByteArrayOutputStream()
        file.copyResponse(response(200, null, "abcdefgh"), 0, null, { true }, { assertNull(it) }) { bytes, n ->
            restart.write(bytes, 0, n)
        }
        assertEquals("abcdefgh", restart.toString())
    }

    @Test fun serverSharesTheExplicitPhoneAndTvConfirmationAndGenerationBoundWorker() {
        fun read(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()
        val detail = read("ui/viewmodel/DetailViewModel")
        assertTrue(detail.contains(".serverOriginal(source, episode)"))
        assertTrue(detail.contains("sourceRequestFence.accepts(request"))
        assertTrue(detail.contains("original.current()"))
        for (screen in listOf("ui/screens/DetailScreen", "ui/tv/TvDetailScreen")) {
            assertTrue(read(screen).contains("ServerDownloadConfirmation(viewModel)"))
            assertFalse(read(screen).contains("confirmServerDownload("))
        }
        val prompt = read("ui/components/ServerDownloadConfirmation")
        assertTrue(prompt.contains("viewModel.confirmServerDownload(prompt, resume = prompt.canResume)"))
        assertTrue(prompt.contains("viewModel.confirmServerDownload(prompt, resume = false)"))
        assertTrue(prompt.contains("if (!prompt.current()) return"))
        assertTrue(prompt.contains("cancel.requestFocus()"))
        assertTrue(detail.contains("_serverDownload.compareAndSet(prompt, null)"))
        assertFalse(detail.substringAfter("private fun offerServerDownload").substringBefore("val detail =")
            .contains("UI_MODE_TYPE_TELEVISION"))
        val worker = read("downloads/DownloadWorker")
        assertTrue(worker.indexOf("takeServerPermit(") in 0 until worker.indexOf("val prepared = transfer("))
        assertTrue(read("downloads/DownloadManager").contains("serverPermits.remove(generation)"))
        assertTrue(read("downloads/DownloadedPlayback").contains("if (record.serverOriginal != null) 0L"))
        assertTrue(read("downloads/ServerOriginalFile").contains("opened.compareAndSet(false, true)"))
    }
}

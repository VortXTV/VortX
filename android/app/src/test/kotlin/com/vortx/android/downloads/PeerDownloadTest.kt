package com.vortx.android.downloads

import com.vortx.android.engine.PeerDownloadFile
import com.vortx.android.engine.PeerDownloadOffer
import com.vortx.android.engine.PeerDownloadSelection
import com.vortx.android.engine.TorrentTransferFacts
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.ui.components.peerDownloadLine
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import okhttp3.Interceptor
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class PeerDownloadTest {
    @get:Rule val cache = TemporaryFolder()
    private val owner = PlaybackOwnerToken()
    private val hash = "a".repeat(40)
    private val base = "http://127.0.0.1:41236"
    private val source = StreamSource("row", "addon", "fixture", isTorrent = true, infoHash = hash,
        fileIdx = 0, sourceInstallation = SourceInstallation(), nativePlaybackToken = "installed").withDeclaredIndex(0)
    private val row = DownloadRecord(id = "peer", name = "video", contentId = "series", videoId = "series:0:2",
        type = "series", season = 0, episode = 2, state = DownloadState.DOWNLOADING, transferGeneration = "g",
        localFilename = "peer.mp4", isTorrent = true, remoteURL = PeerDownload.MARKER)

    @Test fun onlyAnExplicitInstalledIndexCanAuthorizeThisFile() {
        fun allowed(s: StreamSource) = PeerDownloadSelection.declared(s, source)
        assertTrue(allowed(source))
        for (other in listOf(source.copy(fileIdx = null), source.copy(fileIdx = 1), source.copy(fileIdx = -1),
            source.copy(sourceInstallation = SourceInstallation()), source.copy(nativePlaybackToken = "replacement"),
            source.copy(infoHash = "b".repeat(40)), source.copy(ytId = "clip"), source.copy(externalUrl = "hand-off"),
            source.copy(fileMustInclude = "pattern"), source.copy(usenetServers = listOf("private")),
            source.copy(url = "https://example.invalid/direct"), source.copy(nzbUrl = "other"))) assertFalse(allowed(other))
        for (raw in listOf(null, "0", 0.0, 1L, true)) {
            assertFalse(PeerDownloadSelection.declared(source, source.copy().withDeclaredIndex(raw)))
        }
        assertTrue(PeerDownloadSelection.declared(source, source.copy().withDeclaredIndex(0L)))
        assertFalse(PeerDownloadSelection.noProvider(null, 1L))
        assertFalse(PeerDownloadSelection.noProvider(1L to listOf("configured"), 1L))
        assertFalse(PeerDownloadSelection.noProvider(1L to emptyList<String>(), 2L))
        assertFalse(PeerDownloadSelection.noProvider(-1L to emptyList<String>(), -1L))
        assertTrue(PeerDownloadSelection.noProvider(1L to emptyList<String>(), 1L))
    }

    @Test fun discoveryReturnsAColdSingleUseQuestionOnlyToTheOriginalViewer() = runBlocking {
        var selected = true
        var verified = 0
        val prompt = PeerDownloadOffer(owner, hash, 0, PeerDownloadSelection { selected }, { true }) {
            verified++
            true
        }
        val groups = listOf(StreamGroup("addon", listOf(source)))
        val answer = DownloadDiscovery.resolve(source, { groups }, { true }) { Result.failure(prompt) }
        assertSame(prompt, answer?.exceptionOrNull())
        assertNull(prompt.confirm(PlaybackOwnerToken()) { true })
        val file = checkNotNull(prompt.confirm(owner) { true })
        assertNull(prompt.confirm(owner) { true })
        assertEquals(0, verified)
        assertEquals(hash, file.hash)
        assertEquals(0, file.index)
        selected = false
        assertFalse(prompt.current())
        val stale = PeerDownloadOffer(owner, hash, 0, PeerDownloadSelection { selected }, { true }) { true }
        assertNull(stale.confirm(owner) { true })
        selected = true
        assertNull(stale.confirm(owner) { true })
        assertTrue(file.mayStart())
        owner.retire()
        assertFalse(file.live())
    }

    @Test fun losingTheMountedAccountFailsClosedButDoesNotSwallowCancellation() {
        val gone = { error("retired") }
        val prompt = PeerDownloadOffer(owner, hash, 0, PeerDownloadSelection { true }, gone) { true }
        assertFalse(prompt.current())
        assertNull(prompt.confirm(owner) { true })
        val file = PeerDownloadFile(owner, hash, 0, gone) { true }
        assertFalse(file.live())
        assertNull(PeerDownload.bind(row, file) { 0L })
        try {
            PeerDownloadFile(owner, hash, 0, { throw CancellationException() }) { true }.live()
            fail("cancel")
        } catch (_: CancellationException) { }
    }

    private var now = 0L
    private fun bind(permitted: () -> Boolean = { true }): PeerDownload {
        val file = PeerDownloadFile(owner, hash, 0, { true }, permitted)
        val bound = checkNotNull(PeerDownload.bind(row, file) { now })
        assertNull(PeerDownload.bind(row.copy(transferGeneration = "other"), file) { now })
        return bound
    }

    @Test fun rowStorageCannotRecreateATransferOrRetainItsAddress() {
        val encoded = DownloadStore.recordToJson(row)
        for (value in listOf(hash, base, "peers", "stats.json")) assertFalse(encoded.toString().contains(value))
        val restored = checkNotNull(DownloadStore.recordFromJson(encoded))
        assertTrue(PeerDownload.requiresReselection(restored))
        assertFalse(PeerDownload.requiresReselection(restored.copy(state = DownloadState.COMPLETED)))
        assertFalse(PeerDownload.requiresReselection(restored.copy(remoteURL = "https://example.invalid/direct")))
        val expired = PeerDownload.interrupted(restored)
        assertEquals(DownloadState.FAILED, expired.state)
        assertNull(expired.transferGeneration)
        assertEquals(PeerDownload.RESELECT, expired.errorText)
        assertFalse(DownloadManager.supportsRowRetry(expired))
        assertFalse(DownloadManager.supportsRowRetry(restored.copy(state = DownloadState.PAUSED)))
        assertTrue(DownloadManager.supportsRowRetry(expired.copy(remoteURL = "https://example.invalid/direct")))
        assertNull(DownloadActivity.find(restored))
    }

    @Test fun exactWorkerAttemptIncludesViewerFileAndGeneration() = runBlocking {
        val peer = bind()
        for (bad in listOf(row.copy(episode = 3), row.copy(transferGeneration = "other"), row.copy(id = "other"),
            row.copy(localFilename = "else.mp4"), row.copy(headers = mapOf("x" to "v")),
            row.copy(videoId = "series:1:2"), row.copy(state = DownloadState.PAUSED))) {
            assertFalse(peer.claim(bad, owner))
        }
        assertFalse(peer.claim(row, PlaybackOwnerToken()))
        assertTrue(peer.claim(row, owner))
        assertFalse(peer.claim(row, owner))
        assertNull(DownloadActivity.begin(row.id, "g", PlaybackOwnerToken(), peer))
        val attempt = checkNotNull(DownloadActivity.begin(row.id, "g", owner, peer))
        try {
            assertSame(attempt, DownloadActivity.find(row.copy(bytesDone = 16)))
            assertNull(DownloadActivity.find(row.copy(transferGeneration = "other")))
            assertNull(peer.sample { true })
            peer.retire()
            assertNull(DownloadActivity.find(row))
            assertFalse(peer.live())
        } finally { attempt.retire() }
        val expired = bind()
        now = 60_000
        assertFalse(expired.claim(row, owner))
    }

    @Test fun expiredRevokedOrCancelledDuringAdmissionReleasesTheUnclaimedGeneration() {
        for (mode in listOf("expired", "revoked", "cancelled")) {
            // The current row, the arriving viewer and the final worker row each check liveness.
            // Advance only on the selected read, after every previous check saw a valid grant.
            for (step in 1..3) {
                val viewer = PlaybackOwnerToken()
                var armed = false
                var reads = 0
                var stops = 0
                val cancellation = CancellationException("worker cancelled")
                val file = PeerDownloadFile(viewer, hash, 0, { true }) { true }
                val peer = checkNotNull(PeerDownload.bind(row, file) {
                    if (!armed) 0L else if (++reads < step) 59_999L else when (mode) {
                        "expired" -> 60_000L
                        "revoked" -> { viewer.retire(); 59_999L }
                        else -> throw cancellation
                    }
                })
                armed = true
                val outcome = runCatching {
                    PeerDownload.takeForWorker(peer, row, row, viewer) {
                        peer.retire()
                        stops++
                    }
                }
                if (mode == "cancelled") assertSame(cancellation, outcome.exceptionOrNull())
                else assertNull(outcome.getOrThrow())
                assertEquals(step, reads)
                assertEquals(1, stops)
                assertFalse(peer.live())
            }
        }
    }

    @Test fun failedAdmissionCleansUpButADuplicateNeverRetiresTheWinningWorker() {
        var stops = 0
        assertNull(PeerDownload.takeForWorker(null, row, row, owner) { stops++ })
        for (changed in listOf(row.copy(transferGeneration = "other"), row.copy(episode = 7))) {
            assertNull(PeerDownload.takeForWorker(bind(), row, changed, owner) { stops++ })
            assertNull(PeerDownload.takeForWorker(bind(), changed, row, owner) { stops++ })
        }
        assertNull(PeerDownload.takeForWorker(bind(), row, row, null) { stops++ })
        assertEquals(6, stops)
        val winner = bind()
        now = 59_999
        assertSame(winner, PeerDownload.takeForWorker(winner, row, row, owner) { stops++ })
        assertNull(PeerDownload.takeForWorker(winner, row, row, owner) { stops++ })
        assertTrue(winner.live())
        now = 60_000
        assertNull(PeerDownload.takeForWorker(winner, row, row, owner) { stops++ })
        assertEquals(6, stops)
    }

    private inner class Runtime : PeerDownloadRuntime {
        val starts = mutableListOf<File>()
        var stops = 0
        var afterStart: () -> Unit = {}
        var origin: String? = base
        override fun start(home: File): Long {
            assertTrue(home.isDirectory)
            assertEquals(cache.root, home.parentFile)
            starts.add(home)
            File(home, "piece").writeText("fixture")
            afterStart()
            return 9L
        }
        override fun origin(handle: Long): String? = origin
        override fun stop(handle: Long) { assertEquals(9L, handle); stops++ }
    }

    private fun client(guard: Interceptor? = null, body: String = "media", type: String = "video/mp4",
                       code: Int = 200, request: (String) -> Unit) =
        OkHttpClient.Builder().followRedirects(false)
            .dns(object : okhttp3.Dns { override fun lookup(hostname: String) = error("No network") })
            .apply { if (guard != null) addInterceptor(guard) }
            .addInterceptor { chain ->
                val media = chain.request()
                assertEquals("GET", media.method)
                assertEquals(setOf("Accept-Encoding"), media.headers.names())
                request(media.url.toString())
                Response.Builder().request(media).code(code).protocol(Protocol.HTTP_1_1).message("synthetic")
                    .body(body.toResponseBody(type.toMediaType())).build()
            }.build()

    private fun confirmed(viewer: PlaybackOwnerToken = owner, info: String = hash, index: Int = 0) =
        PeerDownloadFile(viewer, info, index, { true }) { true }

    private suspend fun interrupted(part: File): PeerPartial {
        val first = bind()
        check(first.claim(row, owner))
        first.transfer(cache.root, { true }, Runtime(), { guard -> client(guard) {} }) { response ->
            val buffer = response.body.bytes()
            first.append(buffer, 2) { part.writeBytes(buffer.copyOf(2)) }
        }
        first.retire()
        return checkNotNull(first.checkpoint())
    }

    private val stopped get() = row.copy(transferGeneration = null, state = DownloadState.PAUSED,
        bytesDone = 2, bytesTotal = 5)
    private val next get() = row.copy(transferGeneration = "next", bytesDone = 2, bytesTotal = 5)

    private fun suffix(guard: Interceptor, status: Int = 206, range: String = "bytes 2-4/5",
                       extra: Pair<String, String>? = null, payload: String = "dia", request: (String?) -> Unit = {}) =
        OkHttpClient.Builder().followRedirects(false).addInterceptor(guard).addInterceptor { chain ->
            val media = chain.request()
            assertEquals("GET", media.method)
            assertEquals("identity", media.header("Accept-Encoding"))
            assertEquals("$base/$hash/0", media.url.toString())
            request(media.header("Range"))
            Response.Builder().request(media).code(status).protocol(Protocol.HTTP_1_1).message("synthetic")
                .addHeader("Content-Range", range).addHeader("Content-Length", payload.length.toString())
                .apply { if (extra != null) addHeader(extra.first, extra.second) }
                .body(payload.toResponseBody("video/mp4".toMediaType())).build()
        }.build()

    @Test fun reselectingAnIdenticalStoppedFileWithNewPermissionReadsOnlyTheMissingBytes() = runBlocking {
        val part = cache.newFile("peer.mp4.part")
        val saved = stopped
        val records = PeerPartials()
        records.remember(saved, interrupted(part))
        val file = confirmed()
        val proof = checkNotNull(records.match(saved, row, file))
        val resumed = checkNotNull(PeerDownload.bind(next, file, proof) { now })
        assertNull(PeerDownload.bind(next, file, proof) { now })
        assertFalse(resumed.claim(row, owner))
        assertTrue(resumed.claim(next, owner))
        val calls = mutableListOf<String?>()
        resumed.transfer(cache.root, { true }, Runtime(), { suffix(it) { header -> calls.add(header) } }, part) {
            val bytes = it.body.bytes()
            resumed.append(bytes, bytes.size) { part.appendBytes(bytes) }
        }
        resumed.retire()
        assertNull(resumed.checkpoint())
        assertEquals("media", part.readText())
        assertEquals(listOf("bytes=2-"), calls)
    }

    @Test fun aPartialIsBoundToOneStoppedRowViewerCatalogueTargetAndTorrentFile() = runBlocking {
        val proof = interrupted(cache.newFile("peer.mp4.part"))
        val saved = stopped
        val records = PeerPartials()
        records.remember(saved, proof)
        assertNull(PeerPartials().match(saved, row, confirmed()))
        assertNull(records.match(saved.copy(), row, confirmed()))
        for (changed in listOf(row.copy(videoId = "else"), row.copy(contentId = "else"),
            row.copy(type = "movie"), row.copy(episode = 9), row.copy(season = 1))) {
            assertNull(records.match(saved, changed, confirmed()))
        }
        for (other in listOf(confirmed(PlaybackOwnerToken()), confirmed(info = "b".repeat(40)), confirmed(index = 1))) {
            assertNull(records.match(saved, row, other))
            assertNull(PeerDownload.bind(next, other, proof) { now })
        }
        assertNull(PeerDownload.bind(next, confirmed()) { now })
        assertNull(PeerDownload.bind(next.copy(bytesDone = 3), confirmed(), proof) { now })
        assertNull(PeerDownload.bind(next.copy(bytesTotal = 6), confirmed(), proof) { now })
        assertNull(PeerDownload.bind(next.copy(id = "else", localFilename = "else.mp4"), confirmed(), proof) { now })
        owner.retire()
        assertNull(records.match(saved, row, confirmed()))
    }

    @Test fun damagedMissingOrRevokedPrefixNeverStartsTheRuntime() = runBlocking {
        val part = cache.newFile("peer.mp4.part")
        val proof = interrupted(part)
        for (mode in listOf("short", "long", "same size", "missing", "symlink", "expiry")) {
            now = 0
            part.delete()
            when (mode) {
                "short" -> part.writeText("m")
                "long" -> part.writeText("med")
                "same size" -> part.writeText("XX")
                "symlink" -> java.nio.file.Files.createSymbolicLink(part.toPath(),
                    cache.newFile("other").also { it.writeText("me") }.toPath())
                "expiry" -> part.writeText("me")
            }
            val runtime = Runtime()
            val peer = checkNotNull(PeerDownload.bind(next, confirmed(), proof) { now })
            check(peer.claim(next, owner))
            var checks = 0
            val error = runCatching {
                peer.transfer(cache.root, {
                    if (mode == "expiry" && ++checks == 2) now = 60_000
                    true
                }, runtime, { error("No GET") }, part) {}
            }
            assertTrue(mode, error.isFailure)
            assertTrue(mode, runtime.starts.isEmpty())
            peer.retire()
            if (mode == "expiry") assertSame(proof, peer.checkpoint()) else assertNull(mode, peer.checkpoint())
        }
    }

    @Test fun ignoredOrAmbiguousRangeNeverConsumesOrTruncatesThePrefix() = runBlocking {
        val part = cache.newFile("peer.mp4.part")
        val proof = interrupted(part)
        val full = "bytes 2-4/5"
        for ((status, range, extra) in listOf(
            Triple(200, full, null), Triple(416, full, null), Triple(206, "bytes 2-4/*", null),
            Triple(206, "bytes 2-3/5", null), Triple(206, "bytes 2-4/6", null), Triple(206, "bytes 1-4/5", null),
            Triple(206, full, "Content-Range" to full), Triple(206, full, "Content-Length" to "3"),
            Triple(206, full, "Content-Length" to "5"), Triple(206, full, "Content-Encoding" to "gzip"),
            Triple(206, full, "Transfer-Encoding" to "chunked")
        )) {
            val peer = checkNotNull(PeerDownload.bind(next, confirmed(), proof) { now })
            check(peer.claim(next, owner))
            var consumed = false
            var calls = 0
            val answer = runCatching {
                peer.transfer(cache.root, { true }, Runtime(), { guard ->
                    suffix(guard, status, range, extra) { calls++ }
                }, part) { consumed = true }
            }
            assertEquals(1, calls)
            assertFalse(consumed)
            assertTrue(answer.isFailure)
            assertEquals("me", part.readText())
            peer.retire()
            assertNull(peer.checkpoint())
        }
    }

    @Test fun changingTheFileAfterVerificationDoesNotLetTheResponseAppendToIt() = runBlocking {
        val part = cache.newFile("peer.mp4.part")
        val proof = interrupted(part)
        val peer = checkNotNull(PeerDownload.bind(next, confirmed(), proof) { now })
        check(peer.claim(next, owner))
        var consumed = false
        val result = runCatching {
            peer.transfer(cache.root, { true }, Runtime(), { guard ->
                suffix(guard) {
                    check(part.delete())
                    part.writeText("XX")
                    check(part.setLastModified(1_700_000_000_000))
                }
            }, part) { consumed = true }
        }
        assertFalse(consumed)
        assertTrue(result.isFailure)
        assertEquals("XX", part.readText())
    }

    @Test fun repeatedInterruptionsAuthenticateAllEarlierBytesAndNeverReopenTheOldWorker() = runBlocking {
        val part = cache.newFile("peer.mp4.part")
        val first = interrupted(part)
        val second = checkNotNull(PeerDownload.bind(next, confirmed(), first) { now })
        check(second.claim(next, owner))
        second.transfer(cache.root, { true }, Runtime(), { suffix(it) }, part) {
            val added = it.body.bytes().copyOf(1)
            second.append(added, 1) { part.appendBytes(added) }
        }
        second.retire()
        val saved = checkNotNull(second.checkpoint())
        assertEquals(3L, saved.done)
        assertFalse(second.live())
        val third = next.copy(transferGeneration = "third", bytesDone = 3)
        val newPeer = checkNotNull(PeerDownload.bind(third, confirmed(), saved) { now })
        check(newPeer.claim(third, owner))
        var requested: String? = null
        newPeer.transfer(cache.root, { true }, Runtime(), { guard ->
            suffix(guard, range = "bytes 3-4/5", payload = "ia") { requested = it }
        }, part) {
            val added = it.body.bytes()
            newPeer.append(added, added.size) { part.appendBytes(added) }
        }
        assertEquals("bytes=3-", requested)
        assertEquals("media", part.readText())
    }

    @Suppress("UNCHECKED_CAST")
    @Test fun pauseAndWorkerStopRetainTheLastSuccessfulWriteEvenBeforeProgressIsPublished() {
        fun <T> state(name: String) = DownloadManager::class.java.getDeclaredField(name).run {
            isAccessible = true
            get(DownloadManager) as T
        }
        val generations = state<MutableMap<String, String>>("activeGenerations")
        val permits = state<MutableMap<String, PeerDownload>>("peerTransfers")
        val records = state<PeerPartials>("peerPartials")
        for (pause in listOf(true, false)) withPeerIndexRow(row) {
            val peer = bind()
            check(row.id !in generations && "g" !in permits)
            generations[row.id] = "g"
            permits["g"] = peer
            try {
                assertSame(peer, DownloadManager.claimPeer(row, "g", owner))
                runBlocking {
                    peer.transfer(cache.root, { true }, Runtime(), { guard -> client(guard) {} }) { response ->
                        val bytes = response.body.bytes()
                        assertEquals(DownloadTransferAdmission.AUTHORIZED,
                            DownloadManager.performTransferFileMutation(row.id, "g") { peer.append(bytes, 2) {} })
                    }
                }
                assertEquals(0L, DownloadStore.record(row.id)?.bytesDone)
                if (pause) DownloadManager.pause(row.id) else DownloadManager.handleTransferStopped(row.id, "g")
                val held = checkNotNull(DownloadStore.record(row.id))
                assertEquals(if (pause) DownloadState.PAUSED else DownloadState.FAILED, held.state)
                assertNull(held.transferGeneration)
                assertFalse(peer.live())
                assertEquals(2L, held.bytesDone)
                assertEquals(5L, held.bytesTotal)
                assertNotNull(records.match(held, row, confirmed()))
                assertEquals(DownloadTransferAdmission.REJECTED,
                    DownloadManager.performTransferFileMutation(row.id, "g") { fail("Stale write") })
                DownloadManager.handleTransferStopped(row.id, "g")
                assertSame(held, DownloadStore.record(row.id))
            } finally {
                generations.remove(row.id)
                permits.remove("g")?.retire()
                records.remember(row, null)
            }
        }
    }

    @Test fun invalidStoredPartDropsTheProofForTheNextConfirmedAttempt() = runBlocking {
        val id = "7bf9e819-7c1b-492e-b37f-8b09ddc8815a"
        val active = next.copy(id = id, localFilename = "$id.mp4")
        val savedRow = stopped.copy(id = id, localFilename = "$id.mp4")
        val bytes = java.security.MessageDigest.getInstance("SHA-256").digest("me".toByteArray())
        val proof = PeerPartial(active, confirmed(), 2L, 5L, bytes)
        val part = File(cache.root, "$id.mp4.part")
        for (mode in listOf("short", "long", "missing", "media", "pending reclaim", "symlink")) {
            part.delete()
            val final = File(cache.root, "$id.mp4").also { it.delete() }
            val tombstone = File(cache.root, "$id.mp4.reclaiming").also { it.delete() }
            when (mode) {
                "short" -> part.writeText("m")
                "long" -> part.writeText("med")
                "media" -> { part.writeText("me"); final.writeText("media") }
                "pending reclaim" -> { part.writeText("me"); tombstone.writeText("media") }
                "symlink" -> java.nio.file.Files.createSymbolicLink(part.toPath(),
                    cache.newFile("redirect").also { it.writeText("me") }.toPath())
            }
            val permits = PeerPartials()
            permits.remember(savedRow, proof)
            val resume = checkNotNull(permits.match(savedRow, row, confirmed()))
            val retry = checkNotNull(PeerDownload.bind(active, confirmed(), resume) { now })
            assertTrue(retry.claim(active, owner))
            assertTrue(mode, runCatching { retry.checkedPart(cache.root) }.isFailure)
            retry.retire()
            val failed = PeerDownload.interrupted(active)
            permits.remember(failed, retry.checkpoint())
            assertNull(mode, permits.match(failed, row, confirmed()))
        }
        check(part.delete())
        part.writeText("me")
        val peer = checkNotNull(PeerDownload.bind(active, confirmed(), proof) { now })
        check(peer.claim(active, owner))
        assertEquals(part, peer.checkedPart(cache.root))
    }

    @Test fun changingThePrefixWhileWaitingForTheFirstBytePreventsTheFirstSuffixWrite() = runBlocking {
        val part = cache.newFile("peer.mp4.part")
        val proof = interrupted(part)
        val peer = checkNotNull(PeerDownload.bind(next, confirmed(), proof) { now })
        check(peer.claim(next, owner))
        peer.transfer(cache.root, { true }, Runtime(), { suffix(it) }, part) { response ->
            peer.checkBeforeAppend()
            val bytes = response.body.bytes()
            // The response headers have been accepted and the output is open when the first read completes.
            part.writeText("XX")
            check(part.setLastModified(1_700_000_000_000))
            var wrote = false
            val result = runCatching { peer.append(bytes, bytes.size) { wrote = true } }
            assertTrue(result.isFailure)
            assertFalse(wrote)
        }
        peer.retire()
        assertNull(peer.checkpoint())
    }

    @Test fun aChangedPathDuringTheSuffixCannotBeCommitted() = runBlocking {
        val part = cache.newFile("peer.mp4.part")
        val proof = interrupted(part)
        val peer = checkNotNull(PeerDownload.bind(next, confirmed(), proof) { now })
        check(peer.claim(next, owner))
        peer.transfer(cache.root, { true }, Runtime(), { suffix(it) }, part) { response ->
            val bytes = response.body.bytes()
            peer.append(bytes, bytes.size) { part.appendBytes(bytes) }
            peer.checkCompleteFile()
            check(part.renameTo(File(cache.root, "old")))
            part.writeText("other")
            assertTrue(runCatching { peer.checkCompleteFile() }.isFailure)
        }
    }

    @Test fun singleSelectedGetWithReadOnlyLiveCompactAndLegacySamplesAndOwnedShutdown() = runBlocking {
        val peer = bind()
        assertTrue(peer.claim(row, owner))
        val native = Runtime()
        val calls = mutableListOf<String>()
        val stats = "$base/$hash/stats.json?view=transfer&fileIdx=0"
        val compact = client(body = """{"infoHash":"$hash","transferVersion":1,"peers":0,"connecting":0}""") { calls.add(it) }
        val legacy = client(body = """{"infoHash":"$hash","peerSearchRunning":true,"peers":2,"swarmConnections":6}""") { calls.add(it) }
        assertNull(peer.sample(compact) { true })
        peer.transfer(cache.root, { true }, native, { guard -> client(guard) { calls.add(it) } }) { response ->
            assertEquals("media", response.body.string())
            assertNull(peer.sample(compact) { false })
            assertEquals(0L, peer.sample(compact) { true }?.peers)
            assertEquals(4L, peer.sample(legacy) { true }?.connecting)
            assertEquals(0, native.stops)
            now = 90_000
            assertTrue(peer.live())
        }
        assertNull(peer.sample(compact) { true })
        assertEquals(listOf("$base/$hash/0", stats, stats), calls)
        assertEquals(1, native.stops)
        assertFalse(native.starts.single().exists())
        assertTrue(runCatching { peer.transfer(cache.root, { true }, native) {} }.isFailure)
        assertEquals(1, native.starts.size)
    }

    @Test fun ownershipLossAndMalformedMediaAlwaysStopOnlyTheirOwnColdHandle() = runBlocking {
        val playback = cache.newFolder("vortx-server")
        for (case in listOf("access", "origin", "redirect", "subtitle", "reader", "cancel", "retire", "account")) {
            var granted = true
            val peer = bind { granted }
            assertTrue(peer.claim(row, owner))
            val native = Runtime()
            if (case == "access") native.afterStart = { granted = false }
            if (case == "origin") native.origin = "http://localhost:4444"
            var consumed = false
            val outcome = runCatching {
                peer.transfer(cache.root, { true }, native, { guard ->
                    client(guard, type = if (case == "subtitle") "text/vtt" else "video/mp4",
                        code = if (case == "redirect") 302 else 200) { if (case == "retire") peer.retire() }
                }) {
                    consumed = true
                    if (case == "cancel") throw CancellationException()
                    if (case == "account") {
                        val late = client(body = """{"infoHash":"$hash","transferVersion":1,"peers":99}""") { owner.retire() }
                        assertNull(peer.sample(late) { true })
                        assertFalse(peer.live())
                    }
                    error("stopped")
                }
            }
            assertTrue(case, outcome.isFailure)
            assertEquals(case, case in listOf("reader", "cancel", "account"), consumed)
            if (case == "cancel") assertTrue(outcome.exceptionOrNull() is CancellationException)
            assertEquals(1, native.stops)
            assertFalse(native.starts.single().exists())
            assertTrue(playback.exists())
        }
    }

    @Test fun observedCountsNeverInventASelectedFileWrite() {
        fun line(sample: TorrentTransferFacts?) = peerDownloadLine("Waiting for file data", "0 B of 2 MB", sample)
        assertEquals("Waiting for file data · Peer stats unavailable · 0 B of 2 MB", line(null))
        assertEquals("Waiting for peers · 0 peers · 0 B of 2 MB", line(TorrentTransferFacts(0, 0, 0, null)))
        assertTrue(line(TorrentTransferFacts(null, 2, null, null)).contains("Peer count unknown · 2 connecting"))
        val bytes = TorrentTransferFacts(1, 0, 1200, 300.0)
        assertEquals("Waiting for file data · 1 peer · 0 B of 2 MB", line(bytes))
        assertFalse(line(bytes).contains("Receiving"))
        assertTrue(peerDownloadLine("Receiving", "13%", bytes).startsWith("Receiving"))
    }

    @Test fun phoneTvAndWorkerUseTheSameChoiceWithoutAPlaybackGrant() {
        fun read(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()
        for (path in listOf("ui/screens/DetailScreen", "ui/tv/TvDetailScreen")) {
            assertTrue(path, read(path).contains("PeerDownloadConfirmation(viewModel)"))
        }
        val prompt = read("ui/components/PeerDownloadConfirmation")
        assertTrue(prompt.contains("your IP address") && prompt.contains("confirmPeerDownload(prompt)"))
        val detail = read("ui/viewmodel/DetailViewModel")
        assertTrue(detail.contains("_peerDownload.compareAndSet(prompt, null)") && detail.contains("DownloadManager.startPeer("))
        val repository = read("engine/NativeCatalogRepository")
        assertTrue(repository.contains("peerAdmission { !parental(read) }") && repository.contains("withContext(selection)"))
        val resolver = read("engine/NativePlaybackResolver").substringAfter("[PeerDownloadSelection]?.let")
            .substringBefore("claimProviderPlay()")
        assertTrue(resolver.contains("profiles.active?.isKids == false") && resolver.contains("keys.torrentServices(account)"))
        assertFalse(resolver.contains("awaitStartIfNeeded") || resolver.contains("transferObservation("))
        val worker = read("downloads/DownloadWorker")
        assertTrue(worker.contains("DownloadManager.claimPeer(") && worker.contains("permit.transfer("))
        val setup = worker.substringAfter("DownloadManager.claimPeer(").substringBefore("if (server) {")
        val guarded = setup.indexOf("try {")
        val foreground = setup.indexOf("setForeground(")
        assertTrue(guarded in 0 until foreground && setup.indexOf("DownloadActivity.begin(") > foreground)
        assertTrue(setup.contains("if (peer != null && it is kotlinx.coroutines.CancellationException) throw it"))
        val manager = read("downloads/DownloadManager")
        val admission = manager.substringAfter("internal fun claimPeer(").substringBefore("private fun stopPeerLocked(")
        assertTrue(admission.contains("!ownsTransferLocked(current, generation)"))
        assertTrue(admission.contains("PeerDownload.takeForWorker(peerTransfers[generation], current, row, viewer)"))
        assertTrue(admission.contains("stopPeerLocked(current, generation)"))
        assertTrue(manager.contains("peerTransfers.remove(generation)?.retire()"))
        assertTrue(manager.substringAfter("fun download(").substringBefore("?.let { existing ->")
            .contains("it.remoteURL == PeerDownload.MARKER && it.state == DownloadState.PAUSED"))
        assertTrue(read("ui/components/TransferStatus").contains("peer.sample { visible() }"))
    }
}

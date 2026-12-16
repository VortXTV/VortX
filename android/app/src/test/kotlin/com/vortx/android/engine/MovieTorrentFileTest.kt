package com.vortx.android.engine

import com.vortx.android.model.StreamSource
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.sync.Mutex
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Test

class MovieTorrentFileTest {
    private val hash = "a".repeat(40)
    private val source = StreamSource("id", "source", "Release 1080p", infoHash = hash, isTorrent = true)
    private val film = """{"name":"Film.mkv","path":"Folder/Film.mkv","length":20}"""
    private val other = """{"name":"Other.mp4","length":30}"""
    private fun files(rows: String = film, source: StreamSource = this.source, id: String = hash) =
        MovieTorrentFile.checked("""{"infoHash":"$id","files":[$rows]}""".toByteArray(), hash, source)

    private suspend fun listingFailure(retire: Boolean, disconnect: Boolean = false) = kotlinx.coroutines.coroutineScope {
        java.net.ServerSocket(0, 2, java.net.InetAddress.getByName("127.0.0.1")).use { listener ->
            listener.soTimeout = 5_000
            val local = LocalMovieServer("http://127.0.0.1:${listener.localPort}", Mutex(), { true })
            val current = java.util.concurrent.atomic.AtomicBoolean(true)
            val requests = java.util.concurrent.atomic.AtomicInteger()
            val server = async(kotlinx.coroutines.Dispatchers.IO) {
                while (requests.get() < 2) {
                    val socket = try { listener.accept() } catch (e: java.net.SocketException) {
                        if (listener.isClosed) break else throw e
                    }
                    socket.use {
                        it.soTimeout = 5_000
                        val input = it.getInputStream().bufferedReader(Charsets.US_ASCII)
                        val headers = generateSequence { input.readLine() }.takeWhile(String::isNotEmpty).toList()
                        assertEquals("POST /$hash/create HTTP/1.1", headers.first())
                        val size = headers.first { h -> h.startsWith("Content-Length:", true) }
                            .substringAfter(':').trim().toInt()
                        repeat(size) { assertTrue(input.read() >= 0) }
                        requests.incrementAndGet()
                        if (retire) current.set(false)
                        if (!disconnect) it.getOutputStream().write(
                            "HTTP/1.1 503 Busy\r\nRetry-After: 0\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".toByteArray()
                        )
                    }
                    if (disconnect) break
                }
            }
            val failure = try {
                runCatching { StreamingServerTransport.movieManifest(null, local, hash, current::get) }.exceptionOrNull()
            } finally { listener.close() }
            server.await()
            requests.get() to failure
        }
    }

    @Test fun aBusyListingRequiresAnotherTapEvenWhenRetryAfterIsZero() = runBlocking {
        val (calls, failure) = listingFailure(retire = false)
        assertEquals(1, calls)
        assertEquals("The server is busy. Select the source to retry.", failure?.message)
    }

    @Test fun retiredViewerNeverGetsALateListingError() = runBlocking {
        for (disconnect in listOf(false, true)) {
            val (calls, failure) = listingFailure(retire = true, disconnect = disconnect)
            assertTrue(failure is kotlinx.coroutines.CancellationException)
            assertEquals(1, calls)
        }
    }

    @Test fun indexedCreatesKeepSuccessfulBodiesWhileMovieListingsRequire200() {
        val bytes = """{"infoHash":"$hash","files":[{"name":"movie.mkv","length":123}]}""".toByteArray()
        fun response(code: Int) = okhttp3.Response.Builder()
            .request(okhttp3.Request.Builder().url("https://fixture.invalid/").build())
            .protocol(okhttp3.Protocol.HTTP_1_1).code(code).message("fixture").body(bytes.toResponseBody()).build()

        for (code in listOf(200, 201, 202, 299)) {
            val (status, body) = StreamingServerTransport.readResponse(response(code), bytes.size)
            assertEquals(code, status)
            assertArrayEquals(bytes, body)
            assertNotNull(StreamingServerTransport.preparedFile(status, body, hash, 0))
            assertEquals(code == 200, runCatching { StreamingServerTransport.checkedManifest(status, body) }.isSuccess)
        }
        assertTrue(runCatching { StreamingServerTransport.readResponse(response(201), bytes.size - 1) }.isFailure)
        for (status in listOf(302, 422, 503, 504)) {
            val result = StreamingServerTransport.readResponse(response(status), 0)
            assertEquals(status, result.first)
            assertTrue(result.second.isEmpty())
        }
    }

    @Test fun failedListingsUseFixedMessagesAndNeverTreatAnErrorAsAFile() {
        val detail = "fixture peer"
        val messages = mapOf(
            422 to "The server could not verify this source. Choose another source.",
            503 to "The server is busy. Select the source to retry.",
            504 to "The server took too long to find the files. Select the source to retry."
        )
        for ((status, message) in messages) {
            val failure = runCatching { StreamingServerTransport.checkedManifest(status, detail.toByteArray()) }
            assertEquals(message, failure.exceptionOrNull()?.message)
        }
        for (status in listOf(404, 405, 501)) {
            val failure = runCatching { StreamingServerTransport.checkedManifest(status, film.toByteArray()) }
            assertTrue(failure.exceptionOrNull()!!.message!!.contains("indexed"))
        }
    }

    @Test fun fullPositionsIncludeSkippedFilesAndNeverGuessZero() {
        val valid = files("""{"name":"Sample.mkv","length":5000},{"name":"sub.srt","length":12},$film""")
        val item = MovieTorrentFile.automatic(valid)!!
        assertEquals("Film.mkv", item.name)
        assertEquals(2, item.index)
        assertEquals(2, nativeTorrentFallbackFileIndex(null, false, item))
        assertEquals(0, nativeTorrentFallbackFileIndex(0, false, item))
        assertNull(nativeTorrentFallbackFileIndex(-1, false, item))
        assertNull(nativeTorrentFallbackFileIndex(null, true, item))
        assertEquals(0, MovieTorrentFile.automatic(files())!!.index)
        assertFalse(item.toString().contains("Film"))
    }

    @Test fun malformedManifestOrUnsupportedFilesCannotGrant() {
        assertTrue(files(id = "b".repeat(40)).isEmpty())
        for (field in listOf("\"length\":0", "\"length\":-1", "\"length\":1.0", "\"length\":\"7\"",
            "\"length\":1,\"length\":1", "\"length\":1,\"index\":2", "\"length\":1,\"fileIdx\":\"0\"",
            "\"length\":1,\"offset\":9223372036854775807")) {
            assertTrue(files(film.replace("\"length\":20", field)).isEmpty())
        }
        for (folder in listOf("Sample", "Samples", "Bonus", "Featurette", "Extras", "Trailers", "Preview1",
            "S01E02", "1x02", "Season.2.Episode.3", "Season 02/Episode 03", "..", "", "C:", "\\u202e")) {
            assertTrue(files(film.replace("Folder", folder)).isEmpty())
        }
        assertTrue(files("""$film,null,$other""").isEmpty())
        assertTrue(files(film.replace("Folder/Film", "Folder/Other")).isEmpty())
        assertTrue(files(List(65) { film }.joinToString(",")).isEmpty())
        assertTrue(files(List(4097) { film.replace("mkv", "txt") }.joinToString(",")).isEmpty())
        assertTrue(MovieTorrentFile.checked(ByteArray(1024 * 1024 + 1), hash, source).isEmpty())
    }

    @Test fun conflictingQualityOrDeclaredFileRequiresChoice() {
        assertNull(MovieTorrentFile.automatic(files("$film,$other")))
        assertEquals(1, files(film.replace("Folder", "2x3D")).size)
        assertTrue(files(film.replace("Folder", "2x04E05")).isEmpty())
        for (dir in listOf("720p", "1280x720", "1280×720", "720", "UHD", "４Ｋ", "2x4K.WEB", "2x720p")) {
            val rows = files(film.replace("Folder", dir))
            assertNull(MovieTorrentFile.automatic(rows))
            assertEquals("Film.mkv", rows.single().name)
            assertTrue(rows.single().quality.isNotBlank())
        }
        assertNull(MovieTorrentFile.automatic(files(source = source.copy(filename = "Other.mkv"))))
        assertNotNull(MovieTorrentFile.automatic(files(source = source.copy(description = "720 MB"))))
        assertNotNull(MovieTorrentFile.automatic(files(film.replace("Folder", "1920x1080"))))
    }

    @Test fun oneCreateAndAnExplicitTapPreserveTheChosenRemoteRoute() = runBlocking {
        var requests = 0
        val selection = StreamingServerSelection("https://server.invalid") { true }
        val (server, live) = selection.movieSelection()
        val chooser = MovieFileChooser()
        val movie = async(start = CoroutineStart.UNDISPATCHED) {
            val picked = resolveMovieFile(source, hash, chooser, live, { true }) {
                requests++
                """{"infoHash":"$hash","files":[$film,$other]}""".toByteArray()
            }
            resolveSelectedStreamingServerTorrent(server!!, hash, picked.index, source.title, live, live) { _, _, _ ->
                StreamingServerPreparedFile(picked.name)
            }
        }
        assertEquals(1, requests)
        val offered = chooser.shown.value!!
        chooser.answer(offered, offered.files.last())
        val playable = movie.await()
        assertEquals("https://server.invalid/$hash/1", playable.url)
        assertTrue(playable.streamingServerRoute!!.permits(playable.url))
        assertEquals(1, requests)
        selection.useEmbedded()
        assertFalse(playable.streamingServerRoute!!.permits(playable.url))
        val embedded = selection.movieSelection()
        selection.save("https://server.invalid")
        selection.useEmbedded()
        assertFalse(embedded.second())
    }

    @Test fun noCreateWithoutApprovalAndNoGuessAfterRetirementOrFailure() = runBlocking {
        var requests = 0
        var alive = false
        val chooser = MovieFileChooser()
        suspend fun attempt() = runCatching {
            resolveMovieFile(source, hash, chooser, { alive }, { true }) {
                requests++
                alive = false
                """{"infoHash":"$hash","files":[$film]}""".toByteArray()
            }
        }
        assertTrue(attempt().isFailure)
        assertEquals(0, requests)
        alive = true
        assertTrue(attempt().isFailure)
        assertEquals(1, requests)
        assertNull(chooser.shown.value)
        val unsupported = runCatching { StreamingServerTransport.checkedManifest(405, byteArrayOf()) }
        val retry = runCatching { StreamingServerTransport.checkedManifest(503, byteArrayOf()) }
        assertTrue(unsupported.exceptionOrNull()!!.message!!.contains("indexed"))
        assertTrue(retry.exceptionOrNull()!!.message!!.contains("retry"))
        assertTrue(runCatching { StreamingServerTransport.checkedManifest(302, film.toByteArray()) }.isFailure)
    }

    @Test fun localRequestOwnsTheListenerUntilReadButNeverAcrossTheDialog() = runBlocking {
        val lock = Mutex()
        var active = true
        assertTrue(runCatching { LocalMovieServer("https://other.invalid", lock, { true }) }.isFailure)
        val local = LocalMovieServer("http://127.0.0.1:14000", lock, { active })
        val chooser = MovieFileChooser()
        val held = async(start = CoroutineStart.UNDISPATCHED) {
            resolveMovieFile(source, hash, chooser, local.retained, local.admitted) {
                local.read {
                    assertTrue(lock.isLocked)
                    """{"infoHash":"$hash","files":[$film,$other]}""".toByteArray()
                }
            }
        }
        assertFalse(lock.isLocked)
        val prompt = chooser.shown.value!!
        active = false
        chooser.answer(prompt, prompt.files.first())
        held.join()
        assertTrue(held.isCancelled)
        assertTrue(runCatching { local.read { fail("Retired listener was read") } }.isFailure)
    }

    @Test fun selectedSiblingUsesOnlyItsOwnPlaybackMetadata() {
        val previous = source.copy(title = "Original Dolby Vision Atmos", filename = "Original.mkv",
            videoHash = "other", videoSize = 99)
        val chosen = files("$film,$other", previous).last().playbackMetadata(previous)
        assertEquals("Other.mp4", chosen.filename)
        assertNull(chosen.videoHash)
        assertEquals(30L, chosen.videoSize)
        assertFalse(StreamRanking.isDolbyVision(chosen))
        assertFalse(StreamRanking.isAtmos(chosen))
    }

    @Test fun linkRetirementReleasesBusyButNeverConsumesCoroutineCancellation() = runBlocking {
        var working = true
        val expired = com.vortx.android.ui.search.resolvePlayLinkChoice({
            throw kotlinx.coroutines.CancellationException("retired")
        }) { working = false }
        assertTrue(expired.isFailure)
        assertFalse(working)
        working = true
        val held = async(start = CoroutineStart.UNDISPATCHED) {
            com.vortx.android.ui.search.resolvePlayLinkChoice({ kotlinx.coroutines.awaitCancellation() }) { working = false }
        }
        held.cancelAndJoin()
        assertTrue(held.isCancelled)
        assertFalse(working)
    }

    @Test fun aUserMagnetCanListAnEpisodeButNoMovieCanBorrowIt() {
        val data = """{"infoHash":"$hash","files":[${film.replace("Folder", "S01E01")}]}""".toByteArray()
        assertTrue(MovieTorrentFile.checked(data, hash, source).isEmpty())
        assertEquals(1, MovieTorrentFile.checked(data, hash, source, magnet = true).size)
    }

    @Test fun withdrawingTheSourceClosesEvenAnUntouchedDialog() = runBlocking {
        var listed = true
        val chooser = MovieFileChooser()
        val held = async(start = CoroutineStart.UNDISPATCHED) {
            resolveMovieFile(source, hash, chooser, { true }, { listed }) {
                """{"infoHash":"$hash","files":[$film,$other]}""".toByteArray()
            }
        }
        assertNotNull(chooser.shown.value)
        listed = false
        try {
            kotlinx.coroutines.withTimeoutOrNull(1_500) { held.join() }
            assertNull(chooser.shown.value)
            assertTrue(held.isCancelled)
        } finally { held.cancelAndJoin() }
    }

    @Test fun lateOrForeignAnswersCannotChooseForTheNextAttempt() = runBlocking {
        val chooser = MovieFileChooser()
        val options = files("$film,$other")
        val retired = async(start = CoroutineStart.UNDISPATCHED) { chooser.choose(options) { true } }
        val old = chooser.shown.value!!
        retired.cancelAndJoin()
        assertNull(chooser.shown.value)
        val now = async(start = CoroutineStart.UNDISPATCHED) { chooser.choose(options) { true } }
        val fresh = chooser.shown.value!!
        chooser.answer(old, options.last())
        chooser.answer(fresh, files().single())
        assertSame(fresh, chooser.shown.value)
        chooser.answer(fresh, options.last())
        assertSame(options.last(), now.await())
        assertNull(chooser.shown.value)
    }

    @Test fun retiringDuringThePromptOrCancellingNeverStartsAnotherFile() = runBlocking {
        val chooser = MovieFileChooser()
        var valid = true
        val options = files("$film,$other")
        val held = async(start = CoroutineStart.UNDISPATCHED) { chooser.choose(options) { valid } }
        valid = false
        chooser.answer(chooser.shown.value!!, options.last())
        held.join()
        assertTrue(held.isCancelled)
        val retry = async(start = CoroutineStart.UNDISPATCHED) {
            runCatching { chooser.choose(options) { true } }
        }
        chooser.answer(chooser.shown.value!!, null)
        assertTrue(retry.await().isFailure)
    }
}

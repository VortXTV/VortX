package com.vortx.android.player.warm

import com.vortx.android.model.PlaybackContext
import okhttp3.Interceptor
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

internal class EpisodeOrigin(size: Int = 128) {
    val data = ByteArray(size) { it.toByte() }.apply {
        byteArrayOf(0x1a, 0x45, 0xdf.toByte(), 0xa3.toByte()).copyInto(this)
    }
    val requests = CopyOnWriteArrayList<Request>()
    var redirect: String? = "https://media.example/serve?signature=hidden"
    var edit: Response.Builder.(Request) -> Unit = {}
    var body: (ByteArray) -> ByteArray = { it }
    val client = OkHttpClient.Builder().addInterceptor(Interceptor { chain ->
        val req = chain.request()
        requests.add(req)
        val response = Response.Builder().request(req).code(206).protocol(Protocol.HTTP_1_1).message("video")
        val jump = redirect
        if (req.url.host == "addon.example" && jump != null) {
            return@Interceptor response.code(302).header("Location", jump).body(ByteArray(0).toResponseBody()).build()
        }
        val (lo, hi) = req.header("Range")!!.removePrefix("bytes=").split('-').map(String::toInt)
        val end = minOf(hi, data.lastIndex)
        response.header("Content-Type", "video/x-matroska")
            .header("Content-Range", "bytes $lo-$end/${data.size}")
            .header("Content-Length", "${end - lo + 1}").header("ETag", "\"one\"")
            .body(body(data.copyOfRange(lo, end + 1)).toResponseBody())
            .apply { edit(req) }.build()
    }).build()

    fun connection(current: () -> Boolean = { true }) = NextVideoRequests("VortX-test", client, current)
    fun buffered(
        requests: NextVideoRequests = connection(),
        size: Long? = data.size.toLong(),
        url: String = link,
    ) = NextVideoBuffer.load(requests, url, size, headBytes = 32, tailBytes = 12)
    companion object { const val link = "https://addon.example/debrid/movie.mkv?token=private" }
}

class NextVideoBufferTest {
    private fun bytes(video: NextVideoBuffer, low: Long, end: Long): ByteArray =
        ByteArrayOutputStream().apply { video.write(low, end, this) }.toByteArray()

    @Test fun interruptedReadReleasesItsSlotAndReportsAnIoFailure() {
        val client = OkHttpClient.Builder().addInterceptor { throw InterruptedException() }.build()
        val origin = EpisodeOrigin()
        try {
            assertThrows(IOException::class.java) { origin.buffered(NextVideoRequests("test", client) { true }) }
            assertTrue(Thread.currentThread().isInterrupted)
        } finally {
            Thread.interrupted()
        }
        assertEquals(44, origin.buffered().byteCount)
    }

    @Test fun activeSeekDisplacesPendingWorkBeforeOpeningANewConnection() {
        val active = EpisodeOrigin()
        val pending = EpisodeOrigin()
        val opened = CountDownLatch(4)
        val release = CountDownLatch(1)
        val cancelled = CountDownLatch(1)
        fun blocked(origin: EpisodeOrigin, range: String): NextVideoRequests {
            val client = OkHttpClient.Builder().addInterceptor { chain ->
                if (chain.request().header("Range") == range) {
                    opened.countDown()
                    for (i in 0 until 500) {
                        if (release.await(5, TimeUnit.MILLISECONDS)) break
                        if (chain.call().isCanceled()) {
                            if (origin === pending) cancelled.countDown()
                            throw IOException("retired")
                        }
                    }
                    check(release.count == 0L)
                }
                origin.client.interceptors.single().intercept(chain)
            }
            return NextVideoRequests("test", client.build()) { true }
        }
        val pool = Executors.newFixedThreadPool(4)
        try {
            val video = active.buffered(blocked(active, "bytes=32-47"))
            val readers = List(3) { pool.submit<ByteArray> { bytes(video, 32, 48) } }
            val preparation = pool.submit<Boolean> {
                try { pending.buffered(blocked(pending, "bytes=0-31")); true } catch (_: IOException) { false }
            }
            assertTrue(opened.await(2, TimeUnit.SECONDS))
            val extra = EpisodeOrigin()
            assertThrows(IOException::class.java) { extra.buffered() }
            assertTrue(extra.requests.isEmpty())
            assertArrayEquals(active.data.copyOf(9), bytes(video, 0, 9))
            assertEquals(1L, cancelled.count)
            assertArrayEquals(active.data.copyOfRange(64, 74), bytes(video, 64, 74))
            assertTrue(cancelled.await(1, TimeUnit.SECONDS))
            assertFalse(preparation.get(1, TimeUnit.SECONDS))
            release.countDown()
            for (reader in readers) assertArrayEquals(active.data.copyOfRange(32, 48), reader.get(1, TimeUnit.SECONDS))
            assertEquals(44, extra.buffered().byteCount)
        } finally {
            release.countDown()
            pool.shutdown()
            assertTrue(pool.awaitTermination(3, TimeUnit.SECONDS))
        }
    }

    @Test fun consumesTheExactOpeningAndIndexThenReadsOnlyTheMissingBytes() {
        val origin = EpisodeOrigin()
        val video = origin.buffered()
        assertEquals(128L, video.length)
        assertEquals(44, video.byteCount)
        assertFalse(video.toString().contains("hidden"))
        assertArrayEquals(origin.data.copyOfRange(0, 11), bytes(video, 0, 11))
        assertArrayEquals(origin.data.copyOfRange(120, 128), bytes(video, 120, 128))
        assertEquals(3, origin.requests.size)
        assertArrayEquals(origin.data, bytes(video, 0, 128))
        assertEquals(listOf("bytes=0-31", "bytes=0-31", "bytes=116-127", "bytes=32-115"),
            origin.requests.map { it.header("Range") })
        assertEquals(1, origin.requests.count { it.url.host == "addon.example" })
        origin.requests.forEachIndexed { i, request ->
            assertEquals(if (i < 2) null else "\"one\"", request.header("If-Range"))
            assertEquals("identity", request.header("Accept-Encoding"))
            assertEquals("VortX-test", request.header("User-Agent"))
            assertNull(request.header("Authorization"))
            assertNull(request.header("Cookie"))
        }
    }

    @Test fun partialAndAdjacentReadsDoNotReopenTheResolver() {
        for (size in listOf(25, 32, 39, 44, 103)) {
            val origin = EpisodeOrigin(size)
            val video = origin.buffered()
            for (low in listOf(0, 1, 22, size - 1)) {
                for (end in listOf(low + 1, size)) {
                    assertArrayEquals(origin.data.copyOfRange(low, end), bytes(video, low.toLong(), end.toLong()))
                }
            }
            assertEquals(1, origin.requests.count { it.url.host == "addon.example" })
            assertEquals(minOf(44, size), video.byteCount)
        }
    }

    @Test fun neverSplicesTwoFilesOrFollowsAnotherRedirectAfterTheFirstRead() {
        listOf<Response.Builder.() -> Unit>(
            { header("ETag", "\"changed\"") }, { code(200) }, { header("Content-Range", "bytes 32-115/130") },
            { code(302).header("Location", "https://bad.example") }, { header("Content-Encoding", "gzip") }
        ).forEach { change ->
            val origin = EpisodeOrigin()
            val video = origin.buffered()
            origin.edit = { change() }
            val out = ByteArrayOutputStream()
            assertThrows(IOException::class.java) { video.write(32, 116, out) }
            assertEquals(0, out.size())
            assertEquals(4, origin.requests.size)
        }
    }

    @Test fun failsClosedOnProtocolAndSizeErrors() {
        listOf<Response.Builder.() -> Unit>(
            { code(200) }, { code(416) }, { header("Content-Encoding", "br") },
            { header("Content-Type", "application/vnd.apple.mpegURL") }, { header("Content-Type", "text/html") },
            { header("Content-Type", "video/mp4, text/html") }, { header("Content-Encoding", "") },
            { header("Content-Type", "video/mp4; charset=utf-8, text/html") },
            { header("Transfer-Encoding", "chunked") },
            { header("Content-Length", "20000") }, { removeHeader("Content-Range") },
            { header("Content-Range", "bytes 0-31/99999999999999999999999") },
            { addHeader("Content-Range", "bytes 0-31/128") }, { addHeader("ETag", "\"two\"") },
            { removeHeader("ETag") }, { header("ETag", "W/\"weak\"") }, { header("ETag", "\"\"") },
        ).forEach { change ->
            val origin = EpisodeOrigin()
            origin.edit = { change() }
            assertThrows(IOException::class.java) { origin.buffered() }
        }
        assertThrows(IOException::class.java) { EpisodeOrigin().buffered(size = 65L) }
        assertThrows(IOException::class.java) { EpisodeOrigin().apply { body = { it.copyOf(it.size - 1) } }.buffered() }
        assertThrows(IOException::class.java) { EpisodeOrigin().apply { body = { it + 1.toByte() } }.buffered() }
        assertThrows(IOException::class.java) { EpisodeOrigin().apply { data.fill(0) }.buffered() }
        assertThrows(IOException::class.java) {
            EpisodeOrigin().apply { edit = { if (it.header("If-Range") != null) header("ETag", "\"two\"") } }.buffered()
        }
    }

    @Test fun deliveryMustMatchTheAdmittedDestinationAndRange() {
        val exact = "https://media.example/Part%2F1.mp4?signature=x%2By,z%20w&flag=one&flag=two"
        val signed = EpisodeOrigin().apply {
            redirect = exact
            edit = { header("Content-Type", "video/mp4; codecs=\"avc1, mp4a\"") }
        }
        assertEquals(44, signed.buffered().byteCount)
        assertEquals(listOf(EpisodeOrigin.link, exact, exact), signed.requests.map { it.url.toString() })
        for (change in listOf<Request.Builder.() -> Unit>(
            { url("https://unexpected.example/other.mp4") }, { header("Range", "bytes=5-9") },
            { header("Cookie", "fixture") }, { header("Authorization", "fixture") })) {
            val origin = EpisodeOrigin()
            origin.edit = { req -> request(req.newBuilder().apply(change).build()) }
            assertThrows(IOException::class.java) { origin.buffered() }
            assertEquals(2, origin.requests.size)
        }
    }

    @Test fun oversizeDestinationIsDeclinedBeforePreparingOrFollowingIt() {
        val tooLong = "https://media.example/file?signature=" + "a".repeat(32 * 1024)
        val blocked = EpisodeOrigin()
        assertThrows(IOException::class.java) { blocked.buffered(url = tooLong) }
        assertTrue(blocked.requests.isEmpty())
        blocked.redirect = tooLong
        assertThrows(IOException::class.java) { blocked.buffered() }
        assertEquals(1, blocked.requests.size)
    }

    @Test fun permitsOneCompleteResponseWithoutAValidatorOrAProvableModificationDate() {
        val short = EpisodeOrigin(27).apply { edit = { removeHeader("ETag") } }
        assertArrayEquals(short.data, bytes(short.buffered(), 0, 27))
        val origin = EpisodeOrigin()
        val modified = "Wed, 21 Oct 2015 07:28:00 GMT"
        var date = "Wed, 21 Oct 2015 07:29:00 GMT"
        origin.edit = { removeHeader("ETag").header("Date", date).header("Last-Modified", modified) }
        assertArrayEquals(origin.data, bytes(origin.buffered(), 0, 128))
        assertEquals(modified, origin.requests.last().header("If-Range"))
        date = "Wed, 21 Oct 2015 07:28:59 GMT"
        assertThrows(IOException::class.java) { origin.buffered() }
    }

    @Test fun checksEveryHopAndNeverReissuesTheOriginalRequest() {
        for (forbidden in listOf("http://media.example/serve", "https://localhost/o",
            "https://127.0.0.1/a", "https://0x7f000001/a", "https://[::1]/a", "https://192.168.1.4/x",
            "https://u:p@media.example/a", "https://media.example/x.m3u8?x=1", "https://media.example/x.mpd",
            "https://media.example/a#ignored", "https://media.example/a, /other", EpisodeOrigin.link)) {
            val origin = EpisodeOrigin().apply { redirect = forbidden }
            assertThrows(forbidden, IOException::class.java) { origin.buffered() }
            assertEquals(forbidden, 1, origin.requests.size)
        }
        val bad = EpisodeOrigin()
        assertThrows(IOException::class.java) { bad.buffered(url = "https://127.0.0.1/private") }
        assertTrue(bad.requests.isEmpty())
    }

    @Test fun revokedAndRetiredReadsCannotAcquireOrServeBytes() {
        var current = true
        val origin = EpisodeOrigin()
        val requests = origin.connection { current }
        val video = origin.buffered(requests)
        current = false
        assertThrows(IOException::class.java) { bytes(video, 0, 3) }
        assertThrows(IOException::class.java) { bytes(video, 32, 64) }
        requests.close()
        current = true
        assertThrows(IOException::class.java) { bytes(video, 32, 64) }
        assertThrows(IOException::class.java) { origin.buffered(requests) }
        assertEquals(3, origin.requests.size)
    }

    @Test fun refusesAStaleDeliveryUrlBeforeOpeningThePlayer() {
        val now = 1_750_000_000_000L
        fun usable(query: String) = EpisodeOrigin().apply {
            redirect = "https://media.example/file?$query"
        }.buffered().canContinue(now)
        assertFalse(usable("exp=1750000120"))
        assertFalse(usable("expires=1750000120000"))
        assertTrue(usable("exp=1750000121"))
        assertFalse(usable("exp=invalid"))
        assertFalse(usable("exp=1750000121&expires=1"))
        assertFalse(usable("X-Amz-Date=20250101T080000Z&X-Amz-Expires=600"))
        assertFalse(usable("X-Goog-Expires=600"))
        assertTrue(usable("X-Goog-Date=20260101T080000Z&X-Goog-Expires=600"))
        assertTrue(usable("token=opaque"))
        assertTrue(usable("e=1750000121"))
        assertFalse(usable("e=1750000120"))
        assertFalse(usable("e=1750000120000"))
    }

    @Test fun aPlaceholderIdCannotDisproveTheShowButTheEpisodeStillHasToMatch() {
        val context = PlaybackContext(PlaybackContext.Owner("viewer", true), "tt123", "six", "series", 2, 6,
            "tt123", null, PlaybackContext.Provenance(null, null, false, null, null))
        val origin = EpisodeOrigin().apply { redirect = null }
        val link = "https://media.example/Frieren%20S2%20-%2006%20(1080p).mkv"
        var conflicts = 0
        fun read(url: String) = NextVideoBuffer.load(origin.connection(), url, 128L, 32, 12, context,
            onEpisodeConflict = { conflicts++ })
        assertEquals(44, read(link).byteCount)
        assertEquals(0, conflicts)
        assertThrows(IOException::class.java) { read(link.replace("06", "07")) }
        assertThrows(IOException::class.java) { read(link.replace("S2", "S1")) }
        assertEquals(2, conflicts)
    }

    @Test fun animeSeasonLabelsAgreeAcrossRedirectsAndEveryNamedQueryField() {
        val context = PlaybackContext(PlaybackContext.Owner("viewer", true), "show", "six", "series", 2, 6,
            "Jujutsu Kaisen", null, PlaybackContext.Provenance(null, null, false, null, null))
        fun encode(file: String) = java.net.URLEncoder.encode(file, "UTF-8").replace("+", "%20")
        val file = "[ASW] Jujutsu Kaisen 2nd Season - 06 (1080p) [AB12CD34].mkv"
        val source = "https://addon.example/m/" + encode(file)
        val origin = EpisodeOrigin()
        fun read(label: String) = NextVideoBuffer.load(origin.apply {
            redirect = "https://media.example/file?filename=" + encode(file) + "&path=" + encode(label)
        }.connection(), source, 128L, 32, 12, context)
        assertEquals(44, read(file.replace("2nd Season", "S2")).byteCount)
        for (bad in listOf(file.replace("2nd", "3rd"), file.replace("06", "07"), file.replace("06", "06-07"),
            file.replace("Jujutsu Kaisen", "Other"), file.replace("2nd Season", "S02E01-10"),
            file.replace(" 2nd Season", ""), file.replace("ASW", "Deleted Scene"), "S03E06/$file", "S03/$file",
            file.replace("AB12CD34", "07"), file.replace("06", "05-06"), file.replace("2nd Season", "S1-S2"))) {
            origin.requests.clear()
            assertThrows(bad, IOException::class.java) { read(bad) }
            assertEquals(bad, 1, origin.requests.size)
        }
    }

    @Test fun theInitialRequestAndEveryRedirectMustNameTheSelectedEpisode() {
        val target = PlaybackContext(PlaybackContext.Owner("viewer", true), "show", "second", "series", 1, 2,
            "Show", null, PlaybackContext.Provenance(null, null, false, null, null))
        val now = 1_750_000_000_000L
        fun buffered(query: String, source: String = EpisodeOrigin.link, context: PlaybackContext? = target,
                     origin: EpisodeOrigin = EpisodeOrigin()): NextVideoBuffer {
            origin.redirect = "https://media.example/file?$query"
            return NextVideoBuffer.load(origin.connection(), source, origin.data.size.toLong(), 32, 12, context)
        }
        assertTrue(buffered("s=1&e=2").canContinue(now))
        assertTrue(buffered("s=abcXYZ", context = null).canContinue(now))
        assertTrue(buffered("s=abcXYZ&e=4102444800", context = null).canContinue(now))
        assertFalse(buffered("s=abcXYZ&e=1750000120", context = null).canContinue(now))
        assertTrue(buffered("season=01&episode=02&e=1750000121", EpisodeOrigin.link + "&s=1&e=2").canContinue(now))
        assertFalse(buffered("s=1&e=2&expires=1750000120").canContinue(now))
        assertFalse(buffered("s=1&e=2&X-Amz-Expires=120").canContinue(now))
        assertFalse(buffered("season=1&episode=2&e=1750000120").canContinue(now))
        val denied = EpisodeOrigin()
        assertThrows(IOException::class.java) { buffered("token=opaque", EpisodeOrigin.link + "&s=1&e=3", origin = denied) }
        assertTrue(denied.requests.isEmpty())
        for (conflict in listOf("s=1&e=3", "season=1&episode=3", "s=1&e=2&episode=2", "s=1", "s=1&e=two",
            "s=abcXYZ&episode=2", "s=abcXYZ&s=1&e=2", "s=abcXYZ&season=1&episode=2", "s=abcXYZ&s=abcXYZ",
            "s=1&e=2&filename=Show.S01E03.mp4")) {
            val origin = EpisodeOrigin()
            assertThrows(IOException::class.java) { buffered(conflict, origin = origin) }
            assertEquals(1, origin.requests.size)
        }
        assertThrows(IOException::class.java) { buffered("s=1&e=2", context = null) }
        assertThrows(IOException::class.java) { buffered("s=1&e=2", context = target.copy(type = "movie")) }
        assertThrows(IOException::class.java) { buffered("s=1&e=2", context = target.copy(hasExplicitSeason = false)) }
    }

    @Test fun resolverIsRecheckedAfterConnectingAndOnlySentOnce() {
        for (changed in listOf(true, false)) {
            var active = true
            var hits = 0
            val client = OkHttpClient.Builder()
                .addInterceptor { chain ->
                    active = !changed
                    val request = chain.request()
                    if (!changed) chain.proceed(request).close()
                    chain.proceed(request)
                }
                .addInterceptor(NextVideoRequests.beforeSend)
                .addInterceptor { chain ->
                    hits++
                    Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1)
                        .code(206).message("synthetic").body(byteArrayOf().toResponseBody()).build()
                }.build()
            val gate = NextVideoRequests("test", client) { active }
            assertThrows(IOException::class.java) { EpisodeOrigin().buffered(gate) }
            assertEquals(if (changed) 0 else 1, hits)
        }
    }

    @Test fun aConcurrentRejectionStopsOtherReadsBeforeTheNextChunk() {
        val src = EpisodeOrigin()
        val video = src.buffered()
        val out = object : ByteArrayOutputStream() {
            override fun write(bytes: ByteArray, offset: Int, count: Int) {
                super.write(bytes, offset, count)
                if (size() == 32) {
                    src.edit = { header("ETag", "\"changed\"") }
                    assertThrows(IOException::class.java) { video.write(32, 48, ByteArrayOutputStream()) }
                    src.edit = {}
                }
            }
        }
        assertThrows(IOException::class.java) { video.write(0, 128, out) }
        assertEquals(32, out.size())
        assertEquals(4, src.requests.size)
    }
}

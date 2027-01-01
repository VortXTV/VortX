package com.vortx.android.player.mpv

import com.vortx.android.model.ExternalSubtitle
import com.vortx.android.model.Playable
import com.vortx.android.player.subtitles.SubtitleMountBase
import com.vortx.android.player.subtitles.SubtitleMountLedger
import com.vortx.android.player.subtitles.SubtitleTimingContract
import org.json.JSONArray
import org.json.JSONObject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import okhttp3.Request
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.io.InputStream
import java.net.URI
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

class MpvExternalSubtitleTransportTest {
    @Test
    fun `structured subtitle tracks win over legacy URL list`() {
        val playable = Playable(
            url = "https://video.example/movie",
            title = "Movie",
            externalSubtitles = listOf("https://legacy.example/old.srt"),
            externalSubtitleTracks = listOf(
                ExternalSubtitle("https://sidecar.example/new.srt"),
                ExternalSubtitle("https://sidecar.example/new.srt"),
            ),
        )

        assertEquals(
            listOf("https://sidecar.example/new.srt"),
            MpvExternalSubtitleTransport.normalizedTracks(playable).map { it.url },
        )
    }

    @Test
    fun `offline subtitle paths stay local while remote private URLs remain rejected`() {
        assertEquals("/storage/emulated/0/Downloads/sub.srt", MpvExternalSubtitleTransport.localFileFor(
            "/storage/emulated/0/Downloads/sub.srt",
        )?.path)
        assertEquals("/storage/emulated/0/Downloads/sub.srt", MpvExternalSubtitleTransport.localFileFor(
            "file:///storage/emulated/0/Downloads/sub.srt",
        )?.path)
        assertTrue(MpvExternalSubtitleTransport.isContentUri("content://documents/subtitle/42"))
        assertEquals(null, MpvExternalSubtitleTransport.localFileFor("https://127.0.0.1/private.srt"))
        assertEquals(null, MpvExternalSubtitleTransport.requestFor(ExternalSubtitle("https://127.0.0.1/private.srt")))
    }

    @Test
    fun `sidecar headers are isolated sanitized and cache identity does not expose credentials`() {
        val first = MpvExternalSubtitleTransport.sanitizeHeaders(
            linkedMapOf(
                "Authorization" to "Bearer rotated-secret-a",
                "X-Provider-Token" to "one",
                "Host" to "video.example",
                "Content-Length" to "1",
                "Bad\rName" to "no",
                "Referer" to "https://provider.example",
            ),
        )
        val second = MpvExternalSubtitleTransport.sanitizeHeaders(
            mapOf("Authorization" to "Bearer rotated-secret-b"),
        )
        val a = MpvExternalSubtitleTransport.Request(URI("https://1.1.1.1/sub.srt"), first)
        val b = MpvExternalSubtitleTransport.Request(URI("https://1.1.1.1/sub.srt"), second)

        assertEquals(setOf("Authorization", "Referer", "X-Provider-Token"), first.keys)
        assertFalse(first.containsKey("Host"))
        assertFalse(first.containsKey("Content-Length"))
        assertNotEquals(MpvExternalSubtitleTransport.cacheKey(a), MpvExternalSubtitleTransport.cacheKey(b))
        assertFalse(MpvExternalSubtitleTransport.cacheKey(a).contains("rotated-secret-a"))
    }

    @Test
    fun `same origin redirects retain headers while cross origin redirects redact them`() {
        val current = MpvExternalSubtitleTransport.Request(
            URI("https://1.1.1.1/path/sub.srt"),
            mapOf("Authorization" to "Bearer secret", "X-Provider" to "yes"),
        )

        val same = MpvExternalSubtitleTransport.redirectFor(current, "/next.srt", hop = 0)
        val cross = MpvExternalSubtitleTransport.redirectFor(current, "https://8.8.8.8/next.srt", hop = 0)

        assertEquals(current.headers, same?.headers)
        assertTrue(cross?.headers.orEmpty().isEmpty())
    }

    @Test
    fun `unsafe malformed and exhausted redirects are rejected`() {
        val current = MpvExternalSubtitleTransport.Request(URI("https://1.1.1.1/sub.srt"), emptyMap())

        assertEquals(null, MpvExternalSubtitleTransport.redirectFor(current, "http://1.1.1.1/plain.srt", 0))
        assertEquals(null, MpvExternalSubtitleTransport.redirectFor(current, "https://127.0.0.1/private.srt", 0))
        assertEquals(null, MpvExternalSubtitleTransport.redirectFor(current, "https://1.1.1.1/\r\n.srt", 0))
        assertEquals(null, MpvExternalSubtitleTransport.redirectFor(current, "/next.srt", MpvExternalSubtitleTransport.MAX_REDIRECTS))
    }

    @Test
    fun `cancellation propagates and stale subtitle generations cannot mount`() {
        var cancellationRethrown = false
        try {
            MpvExternalSubtitleTransport.rethrowIfFatal(CancellationException("stop"))
        } catch (_: CancellationException) {
            cancellationRethrown = true
        }

        assertTrue(cancellationRethrown)
        assertTrue(MpvExternalSubtitleTransport.shouldMount(7L, 7L))
        assertFalse(MpvExternalSubtitleTransport.shouldMount(7L, 8L))
    }

    @Test
    fun `protected client rejects private and mixed DNS answers before a request can connect`() {
        listOf(
            listOf("127.0.0.1"),
            listOf("1.1.1.1", "127.0.0.1"),
        ).forEach { answers ->
            val dns = MpvExternalSubtitleTransport.publicDns(1_000) { answers.map(java.net.InetAddress::getByName) }
            val client = MpvExternalSubtitleTransport.protectedClient(timeoutMs = 1_000, dns = dns)
            val result = runCatching {
                client.newCall(Request.Builder().url("https://sidecar.test/sub.srt").build()).execute().close()
            }

            assertTrue(result.isFailure)
        }
    }

    @Test
    fun `cancelling a blocked content stream closes it and removes its partial file`() = runBlocking(Dispatchers.Default) {
        val readStarted = CountDownLatch(1)
        val closed = CountDownLatch(1)
        val target = File.createTempFile("vortx-content-test-", ".srt")
        val blockingInput = object : InputStream() {
            override fun read(): Int {
                readStarted.countDown()
                closed.await()
                return -1
            }

            override fun close() {
                closed.countDown()
            }
        }
        val job = launch(Dispatchers.Default) {
            copyBoundedContentSubtitle(
                openInput = { blockingInput },
                target = target,
                maxBytes = 8L * 1024L * 1024L,
                timeoutMs = 20_000L,
            )
        }

        try {
            assertTrue("content read did not begin", readStarted.await(2, TimeUnit.SECONDS))
        } finally {
            job.cancelAndJoin()
        }
        assertTrue("cancellation did not close the live content stream", closed.await(2, TimeUnit.SECONDS))
        assertFalse("partial content subtitle remained", target.exists())
    }

    @Test
    fun `content subtitle deadline is cumulative elapsed time and closes its live stream`() = runBlocking(Dispatchers.Default) {
        val readStarted = CountDownLatch(1)
        val closed = CountDownLatch(1)
        val target = File.createTempFile("vortx-content-deadline-", ".srt")
        val blockingInput = object : InputStream() {
            override fun read(): Int = -1

            override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
                readStarted.countDown()
                closed.await()
                return -1
            }

            override fun close() {
                closed.countDown()
            }
        }
        val startedAt = System.nanoTime()
        val result = runCatching {
            copyBoundedContentSubtitle(
                openInput = { blockingInput },
                target = target,
                maxBytes = 8L * 1024L * 1024L,
                timeoutMs = 100L,
            )
        }
        val elapsedMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - startedAt)

        assertTrue("content read did not begin", readStarted.await(2, TimeUnit.SECONDS))
        assertTrue("deadline did not close the live content stream", closed.await(2, TimeUnit.SECONDS))
        assertTrue("expected deadline failure, got ${result.exceptionOrNull()}", result.exceptionOrNull() is java.util.concurrent.TimeoutException)
        assertTrue("deadline fired too early after ${elapsedMs}ms", elapsedMs >= 75L)
        assertTrue("deadline did not bound elapsed copy time: ${elapsedMs}ms", elapsedMs < 2_000L)
        assertFalse("timed-out content subtitle remained", target.exists())
    }

    /** A native player stand-in: sub-add appends a selected external track; sid selects a listed track. */
    private class FakePort(var sid: Int? = 1) : MpvSubtitlePort {
        val writes = mutableListOf<List<String>>()
        /** A file the native player does not take: the command is seen, no track is added and sid stays. */
        var refuseAdd = false
        private val tracks = mutableListOf(1 to "")
        override fun command(args: Array<String>) {
            writes += args.toList()
            if (args[0] == "sub-add" && !refuseAdd) {
                val id = tracks.maxOf { it.first } + 1
                tracks += id to args[1]
                sid = id
            }
        }
        override fun setProperty(name: String, value: String) {
            writes += listOf(name, value)
            if (name == "sid") sid = value.toIntOrNull()
        }
        override fun trackList(): String = JSONArray(tracks.map { (id, path) ->
            JSONObject().put("id", id).put("type", "sub").put("external", path.isNotEmpty()).put("external-filename", path)
        }).toString()
        override fun sid(): Int? = sid
    }

    private val corrected = SubtitleMountBase.EngineCorrected

    @Test
    fun `a prepared mount only adds its file and is never aligned`() {
        val port = FakePort()
        val mounts = MpvSubtitleMounts(SubtitleMountLedger())
        assertEquals(MpvSubtitleMounts.Result.Mounted(2), mounts.mount(port, "addon:A", corrected, "/cache/a.srt", 10) { true })
        assertEquals(listOf(listOf("sub-add", "/cache/a.srt", "select"), listOf("sub-visibility", "yes")), port.writes)
        port.writes.clear()
        // The same variant in the same load is selected again; no second file is added.
        assertEquals(MpvSubtitleMounts.Result.Reselected(2), mounts.mount(port, "addon:A", corrected, "/cache/b.srt", 10) {
            throw AssertionError("a reselect must not admit a file")
        })
        assertEquals(listOf(listOf("sub-visibility", "yes")), port.writes)
        val mpv = File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()
        val prepared = mpv.substringAfter("override suspend fun mountPreparedSubtitle(")
            .substringBefore("override fun reselectMountedSubtitle(")
        assertTrue(prepared.contains("mountPreparedStreamSubtitle(srt, language, request, subtitleKey, base,"))
        val guarded = prepared.substringAfter("override suspend fun mountPreparedStreamSubtitle(")
        val write = guarded.indexOf("writeCanonicalAddonSubtitle(srt)")
        val mount = guarded.indexOf("subtitleMounts.mount(")
        val returnToPlayer = guarded.indexOf("currentCoroutineContext().ensureActive()", write)
        assertTrue(guarded.indexOf("preparedFile = it") in (write + 1) until returnToPlayer)
        assertTrue(guarded.indexOf("if (!retained) preparedFile?.delete()") > mount)
        assertTrue(guarded.indexOf("!permitsUse()") in 0 until guarded.indexOf("subtitleMounts.reselect("))
        assertTrue(guarded.lastIndexOf("!permitsUse()") in (write + 1) until mount)
        assertTrue(guarded.lastIndexOf("!retainsDisplay()") in (write + 1) until mount)
        assertTrue(prepared.contains("subtitleMounts.mount("))
        listOf("alignMounted", "openSubtitleReference", "SubtitleAlignmentWork", "\"sid\"", "PROP_SID,").forEach {
            assertFalse("prepared mount must not reach $it", prepared.contains(it))
        }
    }

    @Test
    fun `reselect writes only a track the app mounted`() {
        val port = FakePort()
        val mounts = MpvSubtitleMounts(SubtitleMountLedger())
        assertEquals(null, mounts.reselect(port, "addon:A", SubtitleMountBase.Original))
        assertEquals(emptyList<List<String>>(), port.writes)
        mounts.mount(port, "addon:A", SubtitleMountBase.Original, "/cache/a.srt", 10) { true }
        mounts.mount(port, "addon:A", corrected, "/cache/a2.srt", 10) { true }
        port.writes.clear()
        assertEquals(2, mounts.reselect(port, "addon:A", SubtitleMountBase.Original))
        assertEquals(listOf(listOf("sid", "2"), listOf("sub-visibility", "yes")), port.writes)
        port.writes.clear()
        assertEquals(null, mounts.reselect(port, "addon:B", SubtitleMountBase.Original))
        assertEquals(null, mounts.reselect(port, "addon:A", SubtitleMountBase.Ratio(com.vortx.android.player.subtitles.SubtitleFrameRatio.entries.first())))
        assertEquals(emptyList<List<String>>(), port.writes)
        val mpv = File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()
        val reselect = mpv.substringAfter("override fun reselectMountedSubtitle(").substringBefore("\n    override ")
        assertTrue(reselect.contains("subtitleMounts.reselect("))
        assertFalse(reselect.contains("setPropertyString(PROP_SID"))
    }

    @Test
    fun `the 49th distinct mount leaves the active subtitle selected`() {
        val mpv = File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()
        assertTrue(mpv.contains("MAX_RETAINED_SUBTITLE_FILES = SubtitleTimingContract.ANDROID_MPV_RETAINED_FILES"))
        assertTrue(mpv.contains("MAX_RETAINED_SUBTITLE_BYTES = 32L * BYTES_PER_MIB"))
        assertEquals(48, SubtitleTimingContract.ANDROID_MPV_RETAINED_FILES)
        // Every native file mount in the player goes through the ledger first: the one sub-add is in the mounts.
        assertFalse(mpv.contains("\"sub-add\""))
        val mounts = File("src/full/kotlin/com/vortx/android/player/mpv/MpvSubtitleMounts.kt").readText()
        assertEquals(1, Regex("\"sub-add\"").findAll(mounts).count())
        assertTrue(mpv.contains("SubtitleMountLedger(MAX_RETAINED_SUBTITLE_FILES, MAX_RETAINED_SUBTITLE_BYTES)"))
        val port = FakePort()
        val bounded = MpvSubtitleMounts(SubtitleMountLedger(SubtitleTimingContract.ANDROID_MPV_RETAINED_FILES))
        repeat(48) { assertTrue(bounded.mount(port, "addon:$it", SubtitleMountBase.Original, "/cache/$it.srt", 10) { true }
            is MpvSubtitleMounts.Result.Mounted) }
        val active = port.sid
        port.writes.clear()
        assertEquals(MpvSubtitleMounts.Result.Full, bounded.mount(port, "addon:48", SubtitleMountBase.Original, "/cache/48.srt", 10) {
            throw AssertionError("a full ledger must not admit a file")
        })
        assertEquals(active, port.sid)
        assertEquals(emptyList<List<String>>(), port.writes)
        assertEquals(SubtitleMountLedger.MountKey("addon:47", SubtitleMountBase.Original), bounded.ledger.active)
        // The player's own file bound refuses too, and then nothing reaches the native player either.
        val refused = MpvSubtitleMounts(SubtitleMountLedger())
        assertEquals(MpvSubtitleMounts.Result.Full, refused.mount(port, "addon:x", corrected, "/cache/x.srt", 10) { false })
        assertEquals(emptyList<List<String>>(), port.writes)
        assertEquals(0, refused.ledger.count)
    }

    @Test
    fun `a mount the native player cannot confirm is not recorded`() {
        val port = object : MpvSubtitlePort {
            override fun command(args: Array<String>) = Unit
            override fun setProperty(name: String, value: String) = Unit
            override fun trackList(): String = "[]"
            override fun sid(): Int? = 1
        }
        val mounts = MpvSubtitleMounts(SubtitleMountLedger())
        assertEquals(MpvSubtitleMounts.Result.Failed, mounts.mount(port, "addon:A", corrected, "/cache/a.srt", 10) { true })
        assertEquals(0, mounts.ledger.count)
    }

    // Review focus 1: a step after an automatic correction swaps one mounted file for another. The subtitle on
    // screen is left alone until the new file is confirmed, and nothing ever removes, hides or deselects it first.
    @Test
    fun `a prepared mount leaves the old subtitle drawn until the new file is confirmed`() {
        val port = FakePort()
        val mounts = MpvSubtitleMounts(SubtitleMountLedger())
        assertEquals(MpvSubtitleMounts.Result.Mounted(2), mounts.mount(port, "addon:A", SubtitleMountBase.Original,
            "/cache/a.srt", 10) { true })
        val original = SubtitleMountLedger.MountKey("addon:A", SubtitleMountBase.Original)
        port.writes.clear()
        port.refuseAdd = true
        assertEquals(MpvSubtitleMounts.Result.Failed, mounts.mount(port, "addon:A", corrected, "/cache/a2.srt", 10) { true })
        assertEquals(listOf(listOf("sub-add", "/cache/a2.srt", "select"), listOf("sub-visibility", "yes")), port.writes)
        assertEquals("the original stays selected", 2, port.sid)
        assertEquals(original, mounts.ledger.active)
        port.writes.clear()
        port.refuseAdd = false
        assertEquals(MpvSubtitleMounts.Result.Mounted(3), mounts.mount(port, "addon:A", corrected, "/cache/a3.srt", 10) { true })
        assertEquals("the add is the first write", listOf("sub-add", "/cache/a3.srt", "select"), port.writes.first())
        val retiring = port.writes.filter {
            it[0] == "sid" || it[0] == "sub-remove" || it[0] == "sub-reload" || it == listOf("sub-visibility", "no")
        }
        assertEquals(emptyList<List<String>>(), retiring)
        assertEquals(3, port.sid)
        // The original is never removed, so stepping back selects it again without a new file.
        assertTrue(JSONArray(port.trackList()).let { list -> (0 until list.length()).any { list.getJSONObject(it).getInt("id") == 2 } })
        port.writes.clear()
        assertEquals(2, mounts.reselect(port, "addon:A", SubtitleMountBase.Original))
        assertEquals(listOf(listOf("sid", "2"), listOf("sub-visibility", "yes")), port.writes)
    }

    @Test
    fun `no sid write and no media item re-issue is reachable from a prepared mount`() {
        val mpv = File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()
        val reachable = listOf(
            "override suspend fun mountPreparedSubtitle(",
            "private fun retainAlignmentFileLocked(",
            "private fun writeCanonicalAddonSubtitle(",
        ).map { start ->
            assertTrue("missing: $start", mpv.contains(start))
            mpv.substringAfter(start).substringBefore("\n    }\n")
        }
        for (code in reachable) {
            listOf("mpv.", "\"sid\"", "PROP_SID", "loadfile", "playlist", "loadSource(", "\"sub-remove\"",
                "\"sub-reload\"", "alignMounted", "beginSubtitleSelection(").forEach {
                assertFalse("a prepared mount must not reach $it", code.contains(it))
            }
        }
        assertTrue(reachable[0].contains("subtitleMounts.reselect(subtitlePort, subtitleKey, base)"))
        assertTrue(reachable[0].contains("subtitleMounts.mount(subtitlePort, subtitleKey, base, file.absolutePath, byteCount)"))
        // Every native write it reaches is in the mounts: sub-add for a new file, and sid only for a track the
        // ledger recorded in this load (an app-mounted file, never an embedded track).
        val mounts = File("src/full/kotlin/com/vortx/android/player/mpv/MpvSubtitleMounts.kt").readText()
        listOf("\"sid\"", "loadfile", "playlist", "\"sub-remove\"", "\"sub-reload\"").forEach {
            assertFalse("the mounts must not write $it", mounts.contains(it))
        }
        assertEquals(1, Regex(Regex.escape("mpvPrimarySubtitleWrites(")).findAll(mounts).count())
        assertTrue(mounts.contains("private fun select(port: MpvSubtitlePort, trackId: Int, visible: Boolean = true)"))
        assertTrue(mounts.substringAfter("private fun select(").contains("mpvPrimarySubtitleWrites(port.sid(), trackId, visible)"))
        assertEquals(setOf("decision.trackId", "decision.trackId, visible"),
            Regex("""select\(port, ([^)]+)\)""").findAll(mounts).map { it.groupValues[1] }.toSet())
    }

    // Review focus 6: a full ledger mounts nothing, leaves the active subtitle as it is and reaches the timing host
    // as the subtitle limit (N_SUB_LIMIT), never as a plain failure and never through another raw mount.
    @Test
    fun `a full ledger reaches the timing host as the subtitle limit`() {
        val mpv = File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()
        for (start in listOf("override suspend fun selectExternalSubtitleAutomatically(", "override suspend fun selectAddonSubtitle(")) {
            assertTrue("missing: $start", mpv.contains(start))
            val body = mpv.substringAfter(start).substringBefore("\n    override ")
            val noted = body.indexOf("mountedTrack(mount, request).also { limited = mount == MpvSubtitleMounts.Result.Full }")
            val limit = body.indexOf("PlayerExternalSubtitleSelectionResult.LIMIT")
            assertTrue("$start notes a full ledger before it answers", noted in 0 until limit)
            val fallback = body.indexOf("addExternalSubtitle(url, request)")
            assertTrue("$start answers the limit before any raw fallback", fallback < 0 || limit < fallback)
        }
        val prepared = mpv.substringAfter("override suspend fun mountPreparedSubtitle(")
            .substringBefore("override fun reselectMountedSubtitle(")
        assertTrue(prepared.contains("MpvSubtitleMounts.Result.Full -> PlayerSubtitleMountResult.FULL"))
        // A refused mount announces no mount event, so the host never starts a check for a file that is not drawn.
        val announce = mpv.substringAfter("private fun mountedTrack(").substringBefore("\n    }\n")
        val refused = announce.indexOf("MpvSubtitleMounts.Result.Full, MpvSubtitleMounts.Result.Failed -> return null")
        assertTrue(refused in 0 until announce.indexOf("timingGate.mounted(request)"))
    }
}

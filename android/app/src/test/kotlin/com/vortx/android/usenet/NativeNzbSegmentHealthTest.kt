package com.vortx.android.usenet

import com.vortx.android.diagnostics.DiagnosticsLog
import com.vortx.android.engine.nzbPlaybackLifetime
import com.vortx.android.model.Playable
import com.vortx.android.player.selectedFilePlaybackInfo
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import okio.Buffer
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test

/** Every request, including lease cancellation, terminates at the in-memory interceptor. */
class NativeNzbSegmentHealthTest {
    private val lines = CopyOnWriteArrayList<String>()
    private val warnings get() = lines.filter { "missingParts" in it }
    private val sent = CopyOnWriteArrayList<JSONObject>()
    private val paths = CopyOnWriteArrayList<String>()
    private val key = "a".repeat(32)
    private val base = "http://127.0.0.1:1111"
    private val original = NativeNzbTransportTest.CAPABILITIES_WITH_RELEASES
    private val capable = original.dropLast(1) + ""","segmentHealth":1}"""
    private val gapped = """{"key":"$key","segmentHealth":{"missingParts":1}}"""
    private var capability = capable
    private var status = 200
    private var body = gapped
    private var enabled = true
    private var current = true
    private var playback = true
    private var rendering: Thread? = null
    private var workerPolls = 0
    private var access: Any? = Any()
    private var onCreate: () -> Unit = {}
    private val client = OkHttpClient.Builder().addInterceptor { chain ->
        val request = chain.request()
        val path = request.url.encodedPath
        paths += path
        val (code, raw) = when {
            path == "/nzb/capabilities" -> 200 to capability
            path == "/nzb/create" -> {
                val buffer = Buffer()
                request.body!!.writeTo(buffer)
                sent += JSONObject(buffer.readUtf8())
                onCreate()
                status to body
            }
            path.endsWith("/cancel") -> 204 to ""
            else -> error("Unexpected call")
        }
        Response.Builder().request(request).protocol(Protocol.HTTP_1_1).message("local")
            .code(code).body(raw.toResponseBody()).build()
    }.build()

    @Before fun capture() { DiagnosticsLog.linesForTest = lines }
    @After fun release() {
        DiagnosticsLog.linesForTest = null
        client.dispatcher.executorService.shutdown()
    }

    private suspend fun create(cold: Boolean = false): NativeNzbPlayback {
        val transport = if (cold) NativeNzbTransport({ base }, client) else
            NativeNzbTransport({ base }, client, segmentHealthEnabled = { enabled })
        return transport.create(listOf("https://one.invalid/nzb", "https://two.invalid/nzb"),
            listOf("nntp://one.invalid:119/3"), 3000, NativeNzbTransport.Selection(fileIdx = 1),
            playbackIsCurrent = nzbPlaybackLifetime({
                if (Thread.currentThread() === rendering) workerPolls++
                playback
            }, { playback }) { access }, isCurrent = { current })
    }

    private suspend fun played(cold: Boolean = false, expected: Int? = null) {
        val result = create(cold)
        assertEquals("$base/nzb/stream?key=$key", result.url)
        assertEquals(expected, result.lease.selectedNzbMissingParts(result.url))
        result.lease.close()
        NativeNzbTransport.settleOperationCancels()
    }

    @Test fun onlyThisOpenFileCanReportSelectedPartsWithoutAnotherRequest() = runBlocking {
        val opened = create()
        try {
            rendering = Thread.currentThread()
            assertEquals(1, opened.lease.selectedNzbMissingParts(opened.url))
            assertEquals("Info must never poll the worker lifetime", 0, workerPolls)
            val rows = listOf("Source claims" to "Unknown")
            val playable = Playable(opened.url, "Private release", playbackLease = opened.lease)
            val displayed = selectedFilePlaybackInfo(rows, playable) { true }
            assertEquals(listOf("Missing parts" to "1") + rows, displayed)
            // While paused, equal decoder samples alone won't invalidate Compose.
            assertEquals(displayed, selectedFilePlaybackInfo(displayed, playable) { true })
            assertEquals(rows, selectedFilePlaybackInfo(rows, playable.copy(url = opened.url + "other")) { true })
            assertEquals(rows, selectedFilePlaybackInfo(rows, playable.copy(playbackLease = null)) { true })
            assertEquals(rows, selectedFilePlaybackInfo(rows, playable.copy(providerAdmission = { false })) { true })
            assertTrue(selectedFilePlaybackInfo(emptyList(), playable) { true }.isEmpty())
            assertTrue(selectedFilePlaybackInfo(rows, playable) { false }.isEmpty())
            var mounted = true
            val retiring = playable.copy(providerAdmission = { mounted = false; true })
            assertTrue(selectedFilePlaybackInfo(rows, retiring) { mounted }.isEmpty())
            assertEquals(null, opened.lease.selectedNzbMissingParts(opened.url + "other"))
            enabled = false
            assertEquals(null, opened.lease.selectedNzbMissingParts(opened.url))
            assertEquals(rows, selectedFilePlaybackInfo(rows, playable) { true })
            assertEquals(rows, selectedFilePlaybackInfo(displayed, playable) { true })
            enabled = true
            playback = false
            assertEquals(null, opened.lease.selectedNzbMissingParts(opened.url))
            assertEquals(listOf("/nzb/capabilities", "/nzb/create"), paths.filterNot { it.endsWith("/cancel") })
        } finally {
            opened.lease.close()
            NativeNzbTransport.settleOperationCancels()
        }
        playback = true
        assertEquals(null, opened.lease.selectedNzbMissingParts(opened.url))
    }

    @Test fun retainedViewerIsRequiredAndAPickerRoundTripDoesNotRebindTheOpenFile() = runBlocking {
        val original = create()
        try {
            assertEquals(1, original.lease.selectedNzbMissingParts(original.url))
            access = Any()
            assertEquals(null, original.lease.selectedNzbMissingParts(original.url))
            assertTrue(playback)
            assertEquals(1, paths.count { it == "/nzb/create" })
        } finally {
            original.lease.close()
            NativeNzbTransport.settleOperationCancels()
        }
        access = null
        played()
        // No retained UI proof is a reason to omit the count alone.
        val viewer = Any()
        val absent = nzbPlaybackLifetime({ true }, null) { viewer }
        assertTrue(absent())
        assertTrue(!absent.retained())
    }

    @Test fun coldDefaultUsesOnlyAdvertisedHealthAndHonoursRevocation() = runBlocking {
        played(cold = true, expected = 1)
        assertEquals(true, sent.single().get("segmentHealth"))
        assertEquals(listOf("usenet selected_media missingParts=1"), warnings)
        lines.clear()
        enabled = false
        played()
        enabled = true
        capability = original
        played()
        assertTrue(sent.drop(1).none { it.has("segmentHealth") })
        assertTrue(warnings.isEmpty())
        capability = capable
        played(expected = 1)
        assertEquals(true, sent.last().get("segmentHealth"))
        assertEquals(1, sent.last().getInt("fileIdx"))
        assertEquals(2, sent.last().getJSONArray("nzbUrls").length())
        assertEquals(listOf("usenet selected_media missingParts=1"), warnings)
        assertEquals(4, paths.count { it == "/nzb/capabilities" })
        assertEquals(4, paths.count { it == "/nzb/create" })
        assertEquals(4, paths.count { it.endsWith("/cancel") })
        assertEquals(12, paths.size)
    }

    @Test fun capabilityMustBeTheKnownInteger() = runBlocking {
        for (version in listOf("0", "2", "1.0", "1e0", "true", "null", """ "1" """, """{"version":1}""")) {
            capability = original.dropLast(1) + ""","segmentHealth":$version}"""
            played()
        }
        assertTrue(sent.none { it.has("segmentHealth") })
        assertTrue(warnings.isEmpty())
    }

    @Test fun nonPositiveNonIntegerUnknownAndAmbiguousReportsNeverBlockPlayback() = runBlocking {
        for (value in listOf("0", "-1", "2147483648", "1.0", "1e0", "true", "null", """ "1" """, "[]")) {
            body = """{"key":"$key","segmentHealth":{"missingParts":$value}}"""
            played()
        }
        // JSONObject can reject duplicate fields before key admission, depending on the platform.
        assertEquals(null, NativeNzbTransport.selectedMissingParts(
            """{"key":"$key","segmentHealth":{"missingParts":1,"missingParts":1}}"""))
        for (unknown in listOf("null", "true", "{}", "[]", "1", """{"missingParts":1,"complete":false}""")) {
            body = """{"key":"$key","segmentHealth":$unknown}"""
            played()
        }
        body = """{"key":"$key"}"""
        played()
        body = gapped.dropLast(1) + ""","error":"ambiguous"}"""
        played()
        assertTrue(warnings.isEmpty())
        body = gapped.replace("Parts\":1", "Parts\":2147483647")
        played(expected = Int.MAX_VALUE)
        assertEquals(listOf("usenet selected_media missingParts=2147483647"), warnings)
    }

    @Test fun nonSuccessInvalidKeyAndUnmatchedKeepTheirOriginalOutcomes() = runBlocking {
        for (code in listOf(200, 422, 500)) {
            status = code
            body = when (code) {
                200 -> gapped.replace(key, "x")
                422 -> gapped.dropLast(1) + ""","error":"selection_unmatched"}"""
                else -> gapped
            }
            val failure = runCatching { create() }.exceptionOrNull()
            if (code == 422) assertTrue(failure is NativeNzbTransport.SelectionUnmatched)
            else assertTrue(failure is NativeNzbTransport.Unavailable)
            NativeNzbTransport.settleOperationCancels()
        }
        assertTrue(warnings.isEmpty())
    }

    @Test fun revokedOwnerDisabledFlagAndRetiredLeaseSuppressWarning() = runBlocking {
        onCreate = { enabled = false }
        played()
        enabled = true
        onCreate = { NativeNzbTransport.retireAllOperations() }
        played()
        for (change in listOf({ current = false }, { playback = false })) {
            current = true
            playback = true
            onCreate = change
            assertTrue(runCatching { create() }.exceptionOrNull() is CancellationException)
            NativeNzbTransport.settleOperationCancels()
        }
        assertTrue(sent.all { it.get("segmentHealth") == true })
        assertTrue(warnings.isEmpty())
    }

    @Test fun cancellationDuringCreateNeverPublishesALateWarning() = runBlocking {
        val started = CompletableDeferred<Unit>()
        val reply = CompletableDeferred<Unit>()
        onCreate = {
            started.complete(Unit)
            runBlocking { withTimeout(2000) { reply.await() } }
        }
        val pending = async { create() }
        try {
            withTimeout(2000) { started.await() }
            pending.cancel()
        } finally {
            reply.complete(Unit)
        }
        pending.join()
        NativeNzbTransport.settleOperationCancels()
        assertTrue(pending.isCancelled)
        assertTrue(warnings.isEmpty())
    }
}

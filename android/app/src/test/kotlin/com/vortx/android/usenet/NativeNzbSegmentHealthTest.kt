package com.vortx.android.usenet

import com.vortx.android.diagnostics.DiagnosticsLog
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
            playbackIsCurrent = { playback }, isCurrent = { current })
    }

    private suspend fun played(cold: Boolean = false) {
        val result = create(cold)
        assertEquals("$base/nzb/stream?key=$key", result.url)
        result.lease.close()
        NativeNzbTransport.settleOperationCancels()
    }

    @Test fun coldDefaultUsesOnlyAdvertisedHealthAndHonoursRevocation() = runBlocking {
        played(cold = true)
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
        played()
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
        played()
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

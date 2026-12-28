package com.vortx.android.engine

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

class VortxResourceFailureTest {
    private val request = VortxResourceRequest(VortxResourceRequest.Resource.STREAM, "movie", "fixture")
    private val addons = listOf(VortxResourceAddon("a", "https://fixture.invalid/manifest.json"))

    private fun transport(status: String, code: String, http: Any?, content: Any? = null, hold: () -> Unit = {}) =
        object : VortxResourceTransport {
            override fun makeCancellation() = object : VortxResourceCancellation {
                override fun cancel() {}
                override fun close() {}
            }

            override fun load(requestJson: String, cancellation: VortxResourceCancellation): String {
                hold()
                val request = JSONObject(requestJson)
                val error = JSONObject().put("code", code).put("status", http).put("message", "private details")
                val group = JSONObject().put("addonId", "a").put("status", status).put("error", error).put("content", content)
                return request.put("kind", "resource_result").put("cancelled", false)
                    .put("groups", JSONArray().put(group)).toString()
            }
        }

    private fun failure(status: String, code: String, http: Any? = null, content: Any? = null): VortxResourceGroup = runBlocking {
        VortxResourceBridge(transport(status, code, http, content)).use { bridge ->
            bridge.load("viewer", request, addons).groups.single()
        }
    }

    @Test fun aLateRateLimitCannotReachARetiredViewer() = runBlocking {
        val started = CompletableDeferred<Unit>()
        val release = CountDownLatch(1)
        val delayed = transport("error", "http", 429) {
            started.complete(Unit)
            check(release.await(5, TimeUnit.SECONDS))
        }
        VortxResourceBridge(delayed).use { bridge ->
            val old = async { runCatching { bridge.load("viewer", request, addons) } }
            try {
                withTimeout(5000) { started.await() }
                bridge.invalidate()
            } finally {
                release.countDown()
            }
            assertEquals("Resource request superseded", old.await().exceptionOrNull()?.message)
        }
    }

    @Test fun onlyAnExplicitHttpFailureCarriesAnErrorStatus() {
        val limited = failure("error", "http", 429)
        assertEquals(429, limited.httpStatus)
        assertEquals("Add-on rate limited (HTTP 429). Try again later.", listOf(limited).resourceFailureMessage())
        assertEquals("Add-on returned HTTP 503.", listOf(failure("error", "http", 503)).resourceFailureMessage())
        for (invalid in listOf("429", null, 99, 200, 299, 600, 429.5, true, "private details")) {
            val group = failure("error", "http", invalid)
            assertNull(group.httpStatus)
            assertEquals("Add-on returned an HTTP error.", listOf(group).resourceFailureMessage())
        }
        assertNull(failure("error", "network", 429).httpStatus)
        assertNull(failure("timeout", "timeout", 503).httpStatus)
    }

    @Test fun preserveMixedOrUnknownFailuresWithoutEchoingProviderText() {
        val limited = failure("error", "http", 429)
        val ready = VortxResourceGroup("b", "ready", """{"streams":[]}""", null)
        val fallback = "Native metadata unavailable or blocked"
        for (other in listOf(ready, failure("error", "http", 503), failure("timeout", "timeout"),
            failure("cancelled", "cancelled"), failure("error", "private details"))) {
            assertEquals(fallback, listOf(limited, other).resourceFailureMessage(fallback))
            assertEquals(fallback, listOf(other, limited).resourceFailureMessage(fallback))
        }
        assertEquals(fallback, emptyList<VortxResourceGroup>().resourceFailureMessage(fallback))
        assertEquals(fallback, listOf(failure("error", "private details")).resourceFailureMessage(fallback))
        assertEquals(fallback, listOf(failure("cancelled", "cancelled")).resourceFailureMessage(fallback))
    }

    @Test fun timeoutsDoNotImplyAnHttpFailureOrAProviderRetryInterval() {
        assertEquals("Add-on request timed out.", listOf(failure("timeout", "timeout")).resourceFailureMessage())
        assertEquals("Add-on unavailable for this request. Try again.",
            listOf(failure("error", "unavailable")).resourceFailureMessage())
        assertEquals("Try another source", listOf(failure("error", "unavailable"), failure("timeout", "timeout"))
            .resourceFailureMessage("Try another source"))
        assertEquals("Add-on network request failed.", listOf(failure("error", "network")).resourceFailureMessage())
        assertEquals("Could not read the add-on response.", listOf(failure("error", "malformed")).resourceFailureMessage())
        assertEquals("Reached the data limit for add-on results.",
            listOf(failure("error", "body_too_large")).resourceFailureMessage())
    }

    @Test fun anAggregateLimitDoesNotBlameTheNextSmallResponse() {
        val body = """{"streams":[]}"""
        val budget = NativeProviderResultBudget(body.toByteArray().size.toLong())
        fun page(id: String) = VortxResourceSnapshot("viewer", id, 1, request,
            listOf(VortxResourceGroup(id, "ready", body, null)), mapOf(id to "https://fixture.invalid/manifest.json"))
        assertEquals("ready", budget.admit(page("first")).groups.single().status)
        val second = budget.admit(page("second")).groups
        assertEquals("response_budget_exceeded", second.single().errorCode)
        assertEquals("Reached the data limit for add-on results.", second.resourceFailureMessage())
    }

    @Test fun conflictingContentPreventsAnErrorDiagnosis() {
        for (body in listOf(JSONArray(), JSONObject(), "private details", 42)) {
            val http = failure("error", "http", 429, body)
            assertNull(http.httpStatus)
            assertEquals("Unavailable", listOf(http).resourceFailureMessage("Unavailable"))
            val timeout = failure("timeout", "timeout", content = body)
            assertEquals("Unavailable", listOf(timeout).resourceFailureMessage("Unavailable"))
        }
        assertEquals(429, failure("error", "http", 429, JSONObject.NULL).httpStatus)
    }
}

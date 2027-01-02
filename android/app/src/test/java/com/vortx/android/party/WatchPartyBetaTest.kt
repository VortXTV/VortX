package com.vortx.android.party

import com.vortx.android.BuildConfig
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Test

class WatchPartyBetaTest {
    @Test fun packagedBuildCanRequestReadinessUnlessDisabled() {
        val version = BuildConfig.VERSION_NAME
        val build = BuildConfig.VERSION_CODE
        assertTrue(WatchPartyBeta.allowed(version, build) { _, _ -> true })
        assertFalse(WatchPartyBeta.allowed(version, build) { _, _ -> false })
        assertEquals(build.toString(), WatchPartyBeta.request().header("X-VortX-Party-Build"))
    }

    @Test fun readinessChecksTheClientBuildAndFeatureFlag() {
        for (code in listOf(Int.MIN_VALUE, 0, 304, 305, 306, 1000000, Int.MAX_VALUE)) {
            assertFalse(WatchPartyBeta.allowed("0.5.8", code) { _, _ -> true })
        }
        assertTrue(WatchPartyBeta.allowed("0.5.8", 307) { key, fallback ->
            assertEquals("watchPartyBeta2", key)
            fallback
        })
        for (code in listOf(307, 308, 309, 310, 311, 312, 313, 314, 999, 999999)) {
            assertTrue(WatchPartyBeta.allowed("0.5.8", code) { _, _ -> true })
            assertFalse(WatchPartyBeta.allowed("0.5.8", code) { _, _ -> false })
            if (code != BuildConfig.VERSION_CODE) assertFalse(accept(valid.replace(currentBuild, code.toString())))
        }
        assertTrue(WatchPartyBeta.allowed("0.5.9", 314) { _, _ -> true })
        assertFalse(WatchPartyBeta.allowed("0.5.9", 314) { _, _ -> false })
    }

    @Test fun anonymousReadinessIsBoundToTheBetaRouteAndCannotSendCredentials() {
        val request = WatchPartyBeta.request()
        assertEquals("https://api.vortx.tv/v1/watch-parties-beta2/availability", request.url.toString())
        assertEquals("GET", request.method)
        assertNull(request.body)
        assertNull(request.header("Authorization"))
        assertNull(request.header("Cookie"))
        assertEquals(currentBuild, request.header("X-VortX-Party-Build"))
        assertTrue(request.cacheControl.noStore)
        assertTrue(request.cacheControl.noCache)
    }

    private val currentBuild = BuildConfig.VERSION_CODE.toString()
    private val valid = """{"enabled":true,"build":$currentBuild,"protocol":1}"""

    private fun accept(text: String = valid, status: Int = 200, type: String = "application/json",
        cache: String = "no-store", age: String = "0", redirect: Boolean = false): Boolean {
        val request = WatchPartyBeta.request()
        val builder = Response.Builder().protocol(Protocol.HTTP_1_1).code(status).message("test")
            .request(request).header("Age", age).header("Cache-Control", cache)
        if (redirect) builder.priorResponse(Response.Builder().protocol(Protocol.HTTP_1_1).code(302)
            .message("redirect").request(request).build())
        return builder.body(text.toResponseBody(type.toMediaType())).build().use(WatchPartyBeta::accepts)
    }

    @Test fun requireFreshStrictlyTypedProtocolAndBuildWithNoRedirectOrCache() {
        assertTrue(accept())
        assertTrue(accept(""" { "build": $currentBuild, "protocol": 1, "enabled": true } """, type = "application/json; charset=utf-8"))
        assertFalse(accept(status = 201))
        assertFalse(accept(type = "text/plain"))
        assertFalse(accept(cache = "public, max-age=30"))
        assertFalse(accept(age = "1"))
        assertFalse(accept(redirect = true))
        for (invalid in listOf("", "null", valid + "x", valid + valid, valid + " ".repeat(2048),
            valid.replace("true", "false"), valid.replace("true", "\"true\""),
            valid.replace(currentBuild, "304"), valid.replace(currentBuild, "305"), valid.replace(currentBuild, "\"$currentBuild\""),
            valid.replace(currentBuild, "306"), valid.replace(currentBuild, "308"),
            valid.replace(currentBuild, "$currentBuild.0"), valid.replace("1}", "2}"),
            valid.replace("true", "true,\"enabled\":false"), valid.replace("build", "b uild"),
            valid.replace(",\"protocol\":1", ""))) {
            assertFalse(accept(invalid))
        }
    }
}

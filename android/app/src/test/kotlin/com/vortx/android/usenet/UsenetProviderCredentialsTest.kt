package com.vortx.android.usenet

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/// Round-trip tests for [UsenetProviderCredentials] JSON (org.json ships with the platform and with
/// the JVM unit-test classpath via the jsonJvm dependency).
class UsenetProviderCredentialsTest {

    @Test
    fun plainLegacyLoginRemainsReadableForRepairOnly() {
        val original = UsenetProviderCredentials("old.example", 119, "viewer", "fixture", 4, false)
        val parsed = requireNotNull(UsenetProviderCredentials.fromJson(original.toJson()))
        assertEquals(original, parsed)
        assertTrue(!parsed.isValid)
        val old = requireNotNull(UsenetProviderServerList.decode(original.toJson().toString()))
        assertEquals(UsenetProviderServer.LEGACY_ID, old.enabledServers.single().id)
        assertTrue(!old.enabledServers.single().isValid)
        assertEquals(null, old.firstEnabledCredentials)
        assertTrue(!UsenetProviderServerList.isValid(old))
        assertEquals(null, UsenetProviderServerList.decode(original.toJson().put("useSSL", "false").toString()))
        assertEquals(null, UsenetProviderServerList.decode(original.toJson().put("port", 0).toString()))
        assertEquals(null, UsenetProviderServerList.decode(original.toJson().put("version", 99).toString()))
    }

    @Test
    fun `json round-trip preserves every field`() {
        val original = UsenetProviderCredentials(
            host = "news.example.com",
            port = 563,
            username = "user",
            password = "secret",
            maxConnections = 8,
            useSSL = true,
        )

        val restored = UsenetProviderCredentials.fromJson(original.toJson())

        assertEquals(original, restored)
        assertTrue(restored != null)
    }

    @Test
    fun `isValid rejects empty host login plaintext transport or out-of-range numbers`() {
        assertTrue(
            !UsenetProviderCredentials("", 563, "u", "p", 4, true).isValid,
        )
        assertTrue(!UsenetProviderCredentials("h", 0, "u", "p", 4, true).isValid)
        assertTrue(!UsenetProviderCredentials("h", 563, "", "p", 4, true).isValid)
        assertTrue(!UsenetProviderCredentials("h", 563, "u", "", 4, true).isValid)
        assertTrue(!UsenetProviderCredentials("h", 563, "u", "p", 0, true).isValid)
        assertTrue(!UsenetProviderCredentials("h", 563, "u", "p", 101, true).isValid)
        assertTrue(!UsenetProviderCredentials("h", 563, "u", "p", 4, false).isValid)
    }

    @Test
    fun `endpoint never includes credential material`() {
        val credentials = UsenetProviderCredentials(
            host = "news.example.com",
            port = 119,
            username = "a:b",
            password = "p@ss/w",
            maxConnections = 4,
            useSSL = false,
        )
        val endpoint = credentials.nntpEndpoint
        assertEquals("nntp://news.example.com:119/4", endpoint)
        assertTrue("a:b" !in endpoint && "p@ss/w" !in endpoint)
        assertTrue("p@ss/w" !in credentials.toString())
    }

    @Test
    fun `fromJson of garbage yields an INVALID provider not a throw`() {
        val parsed = UsenetProviderCredentials.fromJson(org.json.JSONObject("""{"nope":1}"""))
        assertTrue(parsed == null || !parsed.isValid)
    }
}

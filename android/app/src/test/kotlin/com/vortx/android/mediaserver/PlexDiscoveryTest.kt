package com.vortx.android.mediaserver

import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import kotlin.system.measureTimeMillis
import kotlinx.coroutines.runBlocking
import okhttp3.Dns
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Test

class PlexDiscoveryTest {
    private fun resource(hosts: List<String>, id: String = "paired"): String {
        val connections = hosts.joinToString(",") {
            """{"uri":"https://$it.invalid","local":${it == "local"},"relay":${it == "relay"}}"""
        }
        return """{"name":"Home","provides":"server","clientIdentifier":"$id","accessToken":"per-server","connections":[$connections]}"""
    }

    private class Fixture(val resources: String) {
        val requests = CopyOnWriteArrayList<Request>()
        private val active = AtomicInteger()
        val peak = AtomicInteger()
        val http = MediaServerHttp(MediaServerHttp.client.newBuilder().dns(object : Dns {
            override fun lookup(hostname: String) = error("No DNS")
        }).addInterceptor { chain ->
            val request = chain.request()
            requests += request
            val count = active.incrementAndGet()
            peak.updateAndGet { maxOf(it, count) }
            try {
                val host = request.url.host
                if (host != "plex.tv") Thread.sleep(when {
                    host.startsWith("slow") -> 900L
                    host.startsWith("local") -> 80L
                    else -> 25L
                })
                val body = when (host) {
                    "plex.tv" -> resources
                    "unreachable.invalid" -> "{}"
                    "unrelated.invalid" -> """{"MediaContainer":{"machineIdentifier":"another"}}"""
                    "invalid.invalid" -> """{"MediaContainer":{"machineIdentifier":1}}"""
                    "relay.invalid" -> """<MediaContainer size="0" machineIdentifier="paired"/>"""
                    else -> """{"MediaContainer":{"machineIdentifier":"paired"}}"""
                }
                Response.Builder().request(request).code(if (host == "unreachable.invalid") 503 else 200)
                    .protocol(Protocol.HTTP_1_1).message("fixture").body(body.toResponseBody()).build()
            } finally {
                active.decrementAndGet()
            }
        }.build())

        suspend fun discover() = PlexClient.discoverServers("account-only", "fixture-client", { true }, http)
    }

    @Test fun validateEveryAddressWithoutSendingTheAccountOrServerToken() = runBlocking {
        val hosts = listOf("relay", "unrelated", "unreachable", "direct", "local", "invalid", "direct")
        val fixture = Fixture("[${resource(hosts)},${resource(listOf("elsewhere"), "another")}]")
        val found = fixture.discover().single()
        assertEquals("paired", found.machineId)
        assertEquals("per-server", found.accessToken)
        assertEquals(listOf("https://local.invalid", "https://direct.invalid", "https://relay.invalid"), found.urls)
        assertEquals(8, fixture.requests.size)
        assertEquals("account-only", fixture.requests.first().header("X-Plex-Token"))
        for (request in fixture.requests.drop(1)) {
            assertEquals("/identity", request.url.encodedPath)
            assertNull(request.url.query)
            assertNull(request.header("X-Plex-Token"))
            assertNull(request.header("Authorization"))
        }
        assertTrue(fixture.peak.get() in 2..4)
        val rejected = Fixture("[${resource(listOf("unrelated", "unreachable", "invalid"))}]")
        assertTrue(rejected.discover().isEmpty())
        val owner = Fixture("[${resource(listOf("direct")).replace("per-server", "account-only")}]")
        assertEquals("paired", owner.discover().single().machineId)
        assertNull(owner.requests.last().header("X-Plex-Token"))
        val echoed = Fixture("[${resource(listOf("direct")).replace("direct.invalid", "direct.invalid/%61ccount-only")}]")
        assertTrue(echoed.discover().isEmpty())
        assertEquals(1, echoed.requests.size)
    }

    @Test fun slowServersShareOneBudgetAndEarlierMatchesSurvive() = runBlocking {
        val hosts = listOf("local") + List(32) { "slow$it" }
        val fixture = Fixture("[${resource(hosts)}]")
        val elapsed = measureTimeMillis {
            assertEquals("https://local.invalid", fixture.discover().single().urls.first())
        }
        assertTrue(elapsed < 6_000 && fixture.requests.size < hosts.size)
        assertTrue(fixture.peak.get() in 2..4)
    }
}

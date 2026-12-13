package com.vortx.android.usenet

import com.vortx.android.debrid.DebridOwnerScope
import com.vortx.android.debrid.DebridOwnerToken
import java.io.ByteArrayOutputStream
import java.net.SocketTimeoutException
import javax.net.ssl.SSLHandshakeException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class UsenetProviderLoginCheckTest {
    private val owner = DebridOwnerToken(DebridOwnerScope.Account("owner"), 1)
    private val server = UsenetProviderServer(name = "Home", host = "192.168.1.10", port = 563,
        username = "user", password = "private", maxConnections = 4, useSSL = true)
    private fun saved(row: UsenetProviderServer = server) =
        UsenetProviderRead.Available(owner, UsenetProviderServerList(servers = listOf(row)), 1)
    private var read: UsenetProviderRead = saved()
    private val store = object : UsenetPlaybackProviders {
        override fun snapshot(owner: DebridOwnerToken?) = read
        override fun isCurrent(owner: DebridOwnerToken, expectedRevision: Long) =
            owner == read.owner && expectedRevision == read.revision
    }

    @Test fun onlyARealPasswordChallengeCanSendThePasswordAndNoArticleIsRequested() = runBlocking {
        suspend fun exchange(reply: String, expected: UsenetLoginResult, sent: String) {
            val output = ByteArrayOutputStream()
            val test = UsenetProviderLoginCheck(store) { login, current ->
                usenetLoginExchange(login, reply.byteInputStream(), output, current)
            }
            val result = test.run(saved(), server) { true }
            assertEquals(expected, result)
            assertEquals(sent, output.toString("UTF-8"))
            assertFalse(result.toString().contains("private"))
            assertFalse(result.toString().contains(server.host))
        }
        val user = "AUTHINFO USER user\r\n"
        val both = user + "AUTHINFO PASS private\r\n"
        exchange("200 ready\r\n381 need password\r\n281 welcome\r\n", UsenetLoginResult.SIGNED_IN, both)
        exchange("201 ready\r\n281 accepted\r\n", UsenetLoginResult.USER_ACCEPTED, user)
        exchange("200 ready\r\n481 refusal\r\n", UsenetLoginResult.REFUSED, user)
        exchange("201 ready\r\n381 password\r\n481 echoed private\r\n", UsenetLoginResult.REFUSED, both)
        for (invalid in listOf("3812 spoof", "381x", "383 continue", "480 authentication required", "500 error")) {
            exchange("200 ready\r\n$invalid\r\n", UsenetLoginResult.UNEXPECTED, user)
        }
        exchange("200x\r\n", UsenetLoginResult.UNEXPECTED, "")
        exchange("200 ready\r\n381 password\n", UsenetLoginResult.UNEXPECTED, user)
        exchange("200 ready\r\n381 " + "x".repeat(510) + "\r\n", UsenetLoginResult.UNEXPECTED, user)
        exchange("200 ready\r\n381 pass\r\n2810 spoof\r\n", UsenetLoginResult.UNEXPECTED, both)
    }

    @Test fun plaintextUnconfirmedEditsAndStaleOwnersNeverOpenATransport() = runBlocking {
        var connects = 0
        val test = UsenetProviderLoginCheck(store) { _, _ -> connects++; UsenetLoginResult.SIGNED_IN }
        val plain = server.copy(useSSL = false, port = 119)
        read = saved(plain)
        assertEquals(UsenetLoginResult.TLS_REQUIRED, test.run(saved(plain), plain) { true })
        for (invalid in listOf(server.copy(username = "user\r\nBODY other"), server.copy(password = "p\u0000"),
            server.copy(password = "p".repeat(1025)))) {
            read = saved(invalid)
            assertEquals(UsenetLoginResult.INVALID, test.run(saved(invalid), invalid) { true })
        }
        read = saved()
        assertNull(test.run(saved(), server.copy(host = "foreign.invalid")) { true })
        assertNull(test.run(saved(), server) { false })
        read = saved().copy(owner = owner.copy(generation = 2))
        assertNull(test.run(saved(), server) { true })
        read = saved().copy(revision = 2)
        assertNull(test.run(saved(), server) { true })
        read = UsenetProviderRead.UnavailableOrCorrupt(owner, 1)
        assertNull(test.run(saved(), server) { true })
        assertEquals(0, connects)
    }

    @Test fun lossBetweenChallengesAndRetirementAfterReplyLeaveNoResult() = runBlocking {
        val output = ByteArrayOutputStream()
        var current = true
        val test = UsenetProviderLoginCheck(store) { login, active ->
            usenetLoginExchange(login, "200 ready\r\n381 password\r\n281 signed in\r\n".byteInputStream(), output) {
                if (output.size() > 0) current = false
                active()
            }
        }
        assertNull(test.run(saved(), server) { current })
        assertEquals("AUTHINFO USER user\r\n", output.toString("UTF-8"))
        output.reset()
        val removed = UsenetProviderLoginCheck(store) { login, active ->
            usenetLoginExchange(login, "200 ready\r\n381 password\r\n281 signed in\r\n".byteInputStream(), output) {
                if (output.size() > 0) read = UsenetProviderRead.UnavailableOrCorrupt(owner, 1)
                active()
            }
        }
        assertNull(removed.run(saved(), server) { true })
        assertEquals("AUTHINFO USER user\r\n", output.toString("UTF-8"))
        read = saved()
        val late = UsenetProviderLoginCheck(store) { _, _ ->
            read = saved().copy(revision = 2)
            UsenetLoginResult.SIGNED_IN
        }
        assertNull(late.run(saved(), server) { true })
    }

    @Test fun failedHandshakeTimeoutAndCancellationAreNeverLoginRefusals() = runBlocking {
        val tls = UsenetProviderLoginCheck(store) { _, _ -> throw SSLHandshakeException("private") }
        assertEquals(UsenetLoginResult.TLS_FAILED, tls.run(saved(), server) { true })
        val stalled = UsenetProviderLoginCheck(store) { _, _ -> throw SocketTimeoutException("private") }
        assertEquals(UsenetLoginResult.TIMEOUT, stalled.run(saved(), server) { true })
        val started = CompletableDeferred<Unit>()
        val test = UsenetProviderLoginCheck(store) { _, _ -> started.complete(Unit); awaitCancellation() }
        var published = false
        val job = launch { test.run(saved(), server) { true }; published = true }
        started.await()
        job.cancelAndJoin()
        assertFalse(published)
    }
}

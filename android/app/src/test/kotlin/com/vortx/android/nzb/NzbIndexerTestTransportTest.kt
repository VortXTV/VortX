package com.vortx.android.nzb

import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.URI
import java.util.Collections
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The Test button's live transport (UrlConnectionNzbTestTransport) against a loopback server on 127.0.0.1: a
 * redirect is reported and never followed, a 401 or 403 keeps its body (both the key refusal and the blocked-page
 * reading depend on it), answers are capped, the time budget holds against a stalled or trickling answer, and a
 * refused or non-TLS connection gets its own reason. Nothing leaves this machine.
 */
class NzbIndexerTestTransportTest {
    private val error100 = "<error code='100' description='Incorrect user credentials'/>"

    @Test fun aRedirectIsReportedAndNeverFollowed() = runBlocking {
        LoopbackServer { _, out ->
            out.head(302, "Found", "Location: https://elsewhere.example/api", "Content-Length: 0")
        }.use { server ->
            val reply = UrlConnectionNzbTestTransport.fetch(server.uri("/api?t=caps"), 2_000)
            assertEquals(NzbTestReply.Failed(NzbTestFailure.REDIRECTED), reply)
            assertEquals("only the saved address is asked", listOf("/api?t=caps"), server.paths)
        }
    }

    @Test fun aRefusalSentWith403KeepsItsBody() = runBlocking {
        LoopbackServer { _, out ->
            val body = error100.toByteArray()
            out.head(403, "Forbidden", "Content-Type: application/xml", "Content-Length: ${body.size}")
            out.write(body)
        }.use { server ->
            val reply = UrlConnectionNzbTestTransport.fetch(server.uri("/api"), 2_000) as NzbTestReply.Http
            assertEquals(403, reply.code)
            assertArrayEquals("the error body is read, not dropped", error100.toByteArray(), reply.body)
        }
    }

    @Test fun anAnswerAtTheCapIsReadWholeAndOneByteMoreIsTooLarge() = runBlocking {
        val cap = NzbIndexerClient.MAX_RESPONSE_BYTES
        LoopbackServer { path, out ->
            val size = if (path.startsWith("/over")) cap + 1 else cap
            out.head(200, "OK", "Content-Length: $size")
            out.write(ByteArray(size) { ' '.code.toByte() })
        }.use { server ->
            val atCap = UrlConnectionNzbTestTransport.fetch(server.uri("/at"), 5_000) as NzbTestReply.Http
            assertEquals(cap, atCap.body.size)
            assertEquals(NzbTestReply.Failed(NzbTestFailure.TOO_LARGE), UrlConnectionNzbTestTransport.fetch(server.uri("/over"), 5_000))
        }
    }

    @Test fun aStalledAnswerTimesOutWithinTheBudget() = runBlocking {
        LoopbackServer { _, out ->
            out.head(200, "OK", "Content-Length: 100")
            out.write(ByteArray(10) { 'a'.code.toByte() })
            out.flush()
            Thread.sleep(3_000)
        }.use { server ->
            val started = System.nanoTime()
            val reply = UrlConnectionNzbTestTransport.fetch(server.uri("/api"), 500)
            val tookMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started)
            assertEquals(NzbTestReply.Failed(NzbTestFailure.TIMED_OUT), reply)
            assertTrue("gave up after $tookMs ms", tookMs < 2_500)
        }
    }

    @Test fun aTricklingAnswerStillEndsAtTheDeadline() = runBlocking {
        // A byte every 100 ms never trips the read timeout, so only the transport's own deadline can end it.
        LoopbackServer { _, out ->
            out.head(200, "OK", "Content-Length: 100")
            repeat(100) {
                out.write('a'.code)
                out.flush()
                Thread.sleep(100)
            }
        }.use { server ->
            val started = System.nanoTime()
            val reply = UrlConnectionNzbTestTransport.fetch(server.uri("/api"), 500)
            val tookMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started)
            assertEquals(NzbTestReply.Failed(NzbTestFailure.TIMED_OUT), reply)
            assertTrue("gave up after $tookMs ms", tookMs < 2_500)
        }
    }

    @Test fun aRefusedConnectionIsUnreachable() = runBlocking {
        val closedPort = ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { it.localPort }
        val reply = UrlConnectionNzbTestTransport.fetch(URI("http://127.0.0.1:$closedPort/api"), 2_000)
        assertEquals(NzbTestReply.Failed(NzbTestFailure.UNREACHABLE), reply)
    }

    @Test fun aServerThatDoesNotSpeakTlsIsInsecure() = runBlocking {
        LoopbackServer(answerAtOnce = true) { _, out ->
            out.head(400, "Bad Request", "Content-Length: 0")
        }.use { server ->
            val reply = UrlConnectionNzbTestTransport.fetch(URI("https://127.0.0.1:${server.port}/api"), 2_000)
            assertEquals(NzbTestReply.Failed(NzbTestFailure.INSECURE), reply)
        }
    }

    private fun OutputStream.head(status: Int, reason: String, vararg headers: String) {
        write(("HTTP/1.1 $status $reason\r\n" + headers.joinToString("") { "$it\r\n" } + "Connection: close\r\n\r\n").toByteArray())
    }

    /**
     * A tiny HTTP/1.1 server on 127.0.0.1. Each connection gets its own thread, reads the request head and records
     * its path, then [answer] writes the raw reply. With [answerAtOnce] it answers before reading anything, the way
     * a plain HTTP server meets a TLS greeting.
     */
    private class LoopbackServer(
        private val answerAtOnce: Boolean = false,
        private val answer: (path: String, out: OutputStream) -> Unit,
    ) : AutoCloseable {
        private val socket = ServerSocket(0, 16, InetAddress.getByName("127.0.0.1"))
        val port: Int = socket.localPort
        val paths: MutableList<String> = Collections.synchronizedList(mutableListOf())

        init {
            thread(isDaemon = true, name = "nzb-test-loopback") {
                while (!socket.isClosed) {
                    val client = runCatching { socket.accept() }.getOrNull() ?: break
                    thread(isDaemon = true) { serve(client) }
                }
            }
        }

        fun uri(path: String): URI = URI("http://127.0.0.1:$port$path")

        private fun serve(client: Socket) = runCatching {
            client.use {
                val path = if (answerAtOnce) "" else readPath(client)
                if (!answerAtOnce) paths += path
                client.getOutputStream().let { out ->
                    answer(path, out)
                    out.flush()
                }
            }
        }

        private fun readPath(client: Socket): String {
            val input = client.getInputStream()
            val head = StringBuilder()
            while (!head.endsWith("\r\n\r\n")) {
                val byte = input.read()
                if (byte < 0) break
                head.append(byte.toChar())
            }
            return head.lineSequence().first().split(' ').getOrElse(1) { "" }
        }

        override fun close() {
            socket.close()
        }
    }
}

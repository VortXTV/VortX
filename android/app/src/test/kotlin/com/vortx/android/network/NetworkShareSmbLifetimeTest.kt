package com.vortx.android.network

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.net.ServerSocket
import java.net.Socket
import java.net.URI
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread
import org.junit.Assert.*
import org.junit.Test

/** Existing transport fixtures model an already mounted player. */
internal fun NetworkShareSmbRelay.address(target: SmbTarget): String? =
    prepare(target)?.takeIf { it.mount() }?.address

/** No socket is bound or connected. Only in-memory files and request streams are used. */
class NetworkShareSmbLifetimeTest {
    private val location = checkNotNull(NetworkSharePolicy.smbLocation("smb://fixture.invalid/share/movie.mkv"))
    private fun target(current: () -> Boolean = { true }) =
        SmbTarget(location, NetworkShareClient.Login("", ""), "movie.mkv", current)

    private class Client(address: String) : Socket() {
        private val request = ByteArrayInputStream(
            ("GET " + URI(address).rawPath + " HTTP/1.1\r\nRange: bytes=2-3\r\n\r\n").toByteArray())
        val response = ByteArrayOutputStream()
        override fun setSoTimeout(timeout: Int) = Unit
        override fun getInputStream() = request
        override fun getOutputStream() = response
    }

    private fun NetworkShareSmbRelay.installListener() {
        val listener = object : ServerSocket() { override fun getLocalPort() = 18888 }
        javaClass.getDeclaredField("server").apply { isAccessible = true }.set(this, listener)
    }

    private fun NetworkShareSmbRelay.read(client: Client): String {
        javaClass.getDeclaredMethod("handle", Socket::class.java).apply { isAccessible = true }.invoke(this, client)
        return client.response.toString("US-ASCII")
    }

    private open class File : SmbFileSource {
        override val size = 5L
        override fun read(offset: Long, buffer: ByteArray, length: Int): Int {
            "abcde".toByteArray().copyInto(buffer, 0, offset.toInt(), offset.toInt() + length)
            return length
        }
        override fun close() = Unit
    }

    @Test fun onlyMountedPlaybackMayOpenAndClosedURLsCannotBeReusedByTheSameViewer() {
        val opens = AtomicInteger()
        val relay = NetworkShareSmbRelay({ opens.incrementAndGet(); File() })
        relay.installListener()
        try {
            val rejected = checkNotNull(relay.prepare(target()))
            assertTrue(relay.read(Client(rejected.address)).startsWith("HTTP/1.1 404"))
            rejected.close()
            assertFalse(rejected.mount())
            val first = checkNotNull(relay.prepare(target()))
            val replacement = checkNotNull(relay.prepare(target()))
            assertTrue(first.mount())
            assertTrue(first.mount())
            assertTrue(relay.read(Client(first.address)).endsWith("\r\n\r\ncd"))
            assertTrue(replacement.mount())
            first.close()
            first.close()
            assertFalse(first.mount())
            assertTrue(relay.read(Client(first.address)).startsWith("HTTP/1.1 404"))
            assertTrue(relay.read(Client(replacement.address)).startsWith("HTTP/1.1 206"))
            replacement.close()
            assertTrue(relay.read(Client(replacement.address)).startsWith("HTTP/1.1 404"))
            assertEquals(2, opens.get())
        } finally {
            relay.close()
        }
    }

    @Test fun signOutRevokesTheOriginalGrantWithoutWaitingForANewRequest() {
        var signedIn = true
        val relay = NetworkShareSmbRelay({ error("No file should open") })
        relay.installListener()
        try {
            val old = checkNotNull(relay.prepare(target { signedIn }))
            val other = checkNotNull(relay.prepare(target()))
            assertTrue(old.mount())
            assertTrue(other.mount())
            signedIn = false
            relay.retireStale()
            signedIn = true
            assertFalse(old.mount())
            assertTrue(relay.read(Client(old.address)).startsWith("HTTP/1.1 404"))
            assertTrue(other.mount())
        } finally {
            relay.close()
        }
    }

    @Test fun closingOneGrantInterruptsOnlyItsClientsAndDropsAnOutstandingRead() {
        val entered = CountDownLatch(1)
        val resume = CountDownLatch(1)
        val closed = CountDownLatch(1)
        val firstRead = java.util.concurrent.atomic.AtomicBoolean(true)
        val relay = NetworkShareSmbRelay({
            if (!firstRead.compareAndSet(true, false)) File() else object : File() {
                override fun read(offset: Long, buffer: ByteArray, length: Int): Int {
                    entered.countDown()
                    check(resume.await(5, TimeUnit.SECONDS))
                    return super.read(offset, buffer, length)
                }
                override fun close() { closed.countDown() }
            }
        })
        relay.installListener()
        try {
            val first = checkNotNull(relay.prepare(target()))
            val other = checkNotNull(relay.prepare(target()))
            assertTrue(first.mount())
            assertTrue(other.mount())
            val waiting = Client(first.address)
            val worker = thread(isDaemon = true) { relay.read(waiting) }
            assertTrue(entered.await(5, TimeUnit.SECONDS))
            first.close()
            assertTrue(waiting.isClosed)
            assertTrue(relay.read(Client(other.address)).endsWith("\r\n\r\ncd"))
            resume.countDown()
            assertTrue(closed.await(5, TimeUnit.SECONDS))
            worker.join(5000)
            assertFalse(worker.isAlive)
            assertEquals("", waiting.response.toString("US-ASCII").substringAfter("\r\n\r\n"))
        } finally {
            resume.countDown()
            relay.close()
        }
    }
}

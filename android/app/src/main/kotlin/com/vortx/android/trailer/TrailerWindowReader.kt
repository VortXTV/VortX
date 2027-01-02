package com.vortx.android.trailer

import java.io.EOFException
import java.io.IOException
import java.io.OutputStream
import java.net.HttpURLConnection
import java.nio.ByteBuffer
import java.security.MessageDigest

internal fun trailerTrackKey(track: String): ByteBuffer =
    ByteBuffer.wrap(MessageDigest.getInstance("SHA-256").digest(track.toByteArray()))

/** A refused track stays refused when a player reopens its local connection. Store no URLs or headers. */
internal class TrailerRefusals {
    private val denied = LinkedHashMap<ByteBuffer, Int>()

    /** This handle follows one delivery to the player without retaining its signed address. */
    inner class Track(track: String) {
        private val key = trailerTrackKey(track)
        fun denied() = synchronized(denied) { key in denied }
        fun record(code: Int) = record(key, code)
    }

    fun denial(track: String): Int? = synchronized(denied) { denied[trailerTrackKey(track)] }

    fun record(track: String, code: Int) = record(trailerTrackKey(track), code)

    private fun record(key: ByteBuffer, code: Int): Boolean {
        when (code) {
            401, 403, 407, 410, 429, 451 -> synchronized(denied) {
                denied[key] = code
                if (denied.size > 128) denied.remove(denied.keys.first())
            }
            else -> return false
        }
        return true
    }
}

internal class TrailerWindowReader(
    private val nowMs: () -> Long = { System.nanoTime() / 1_000_000L },
    private val waitMs: (Long) -> Unit = { Thread.sleep(it) },
) {
    private val refusals = TrailerRefusals()
    fun denial(track: String): Int? = refusals.denial(track)
    fun track(track: String) = refusals.Track(track)

    data class Window(val next: Long, val framed: Boolean)

    /** Returns the verified window after complete delivery, or null to close the client. */
    fun transfer(
        track: String,
        start: Long,
        stop: Long,
        length: Long,
        out: OutputStream,
        open: (Long) -> HttpURLConnection,
    ): Window? {
        if (start < 0 || stop < start || stop >= length || stop - start >= WINDOW_SIZE) return null
        val started = nowMs()
        var lastProgress = started
        var next = start
        fun remainingMs(): Long {
            val now = nowMs()
            return minOf(TIMEOUT_MS - (now - lastProgress), MAX_WINDOW_MS - (now - started))
        }
        fun cancelled() = Thread.currentThread().isInterrupted || remainingMs() <= 0
        for (attempt in 1..MAX_ATTEMPTS) {
            if (Thread.currentThread().isInterrupted || denial(track) != null) return null
            val budget = remainingMs()
            if (budget <= 0) return null
            var connection: HttpURLConnection? = null
            var window: Window? = null
            var writing = false
            try {
                connection = open(next)
                connection.connectTimeout = budget.toInt()
                connection.readTimeout = budget.toInt()
                when (val code = connection.responseCode) {
                    200, 206 -> {
                        window = verifiedWindow(connection, code, next, stop, length) ?: return null
                        val complete = body(
                            connection, (window.next - next).toInt(), window.framed,
                            ::cancelled, onRead = { lastProgress = nowMs() },
                        ) { block, offset, count ->
                            // A failed write may have delivered an unknown prefix. Never retry that socket.
                            writing = true
                            out.write(block, offset, count)
                            out.flush()
                            writing = false
                            next += count
                            lastProgress = nowMs()
                        }
                        return if (complete) window else null
                    }
                    408, 500, 502, 503, 504 -> Unit
                    else -> {
                        refusals.record(track, code)
                        return null
                    }
                }
            } catch (_: IOException) {
                if (writing) return null
                if (next == window?.next) return window
                // Reopen only the uncommitted suffix, within this window's original attempt budget.
            } finally {
                connection?.disconnect()
            }
            val backoff = 300L * attempt
            if (Thread.currentThread().isInterrupted || attempt == MAX_ATTEMPTS || remainingMs() <= backoff) return null
            try {
                waitMs(backoff)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                return null
            }
        }
        return null
    }

    private fun verifiedWindow(
        connection: HttpURLConnection, status: Int, start: Long, stop: Long, length: Long,
    ): Window? {
        val range = connection.getHeaderField("Content-Range")
        val last = if (range != null) {
            val fields = CONTENT_RANGE.matchEntire(range.trim())?.groupValues ?: return null
            if (fields[1].toLongOrNull() != start || fields[3].toLongOrNull() != length) return null
            fields[2].toLongOrNull()?.takeIf { it in start..stop } ?: return null
        } else if (status == 200) stop else return null
        val size = (last - start + 1).toInt()
        val declared = connection.getHeaderField("Content-Length")
        if (declared != null && declared.trim().toLongOrNull() != size.toLong()) return null

        return Window(last + 1, range != null || declared != null)
    }

    private fun body(
        connection: HttpURLConnection, size: Int, framed: Boolean,
        cancelled: () -> Boolean, onRead: () -> Unit, send: (ByteArray, Int, Int) -> Unit,
    ): Boolean {
        // Keep large upstream windows, but feed the player promptly. An unframed 200 still needs
        // exact EOF validation before the first byte. Always withhold the final block until EOF.
        val data = ByteArray(if (framed) minOf(size, BLOCK_SIZE) else size)
        connection.inputStream.use { input ->
            var remaining = size
            while (remaining > 0) {
                val count = minOf(remaining, data.size)
                var offset = 0
                while (offset < count) {
                    if (cancelled()) return false
                    val read = input.read(data, offset, minOf(count - offset, BLOCK_SIZE))
                    if (read <= 0) throw EOFException()
                    if (cancelled()) return false
                    // Timely inbound progress renews only the idle timeout. Only flushed bytes
                    // advance the retry position, even if an unframed body takes longer to validate.
                    onRead()
                    offset += read
                }
                if (remaining == count && input.read() != -1) return false
                var sent = 0
                while (sent < count) {
                    if (cancelled()) return false
                    val block = minOf(count - sent, BLOCK_SIZE)
                    send(data, sent, block)
                    sent += block
                }
                remaining -= count
            }
        }
        return true
    }

    companion object {
        // Probe with enough split audio to start promptly even if the provider omits framing.
        // Only unframed audio needs smaller subsequent windows to keep exact EOF within the stall budget.
        fun requestSize(audio: Boolean, previous: Window?): Int = when {
            !audio -> WINDOW_SIZE
            previous == null -> 128 * 1024
            !previous.framed -> 192 * 1024
            else -> WINDOW_SIZE
        }

        const val WINDOW_SIZE = 1_048_576
        private const val MAX_ATTEMPTS = 4
        private const val BLOCK_SIZE = 16 * 1024
        private const val TIMEOUT_MS = 20_000L
        private const val MAX_WINDOW_MS = 90_000L
        private val CONTENT_RANGE = Regex("bytes ([0-9]+)-([0-9]+)/([0-9]+)", RegexOption.IGNORE_CASE)
    }
}

package com.vortx.android.trailer

import java.io.EOFException
import java.io.IOException
import java.io.OutputStream
import java.net.HttpURLConnection
import java.nio.ByteBuffer
import java.security.MessageDigest

/** A refused track stays refused when a player reopens its local connection. Store no URLs or headers. */
internal class TrailerRefusals {
    private val denied = LinkedHashMap<ByteBuffer, Int>()

    private fun trackKey(track: String): ByteBuffer =
        ByteBuffer.wrap(MessageDigest.getInstance("SHA-256").digest(track.toByteArray()))

    fun denial(track: String): Int? = synchronized(denied) { denied[trackKey(track)] }

    fun record(track: String, code: Int): Boolean {
        when (code) {
            401, 403, 407, 410, 429, 451 -> synchronized(denied) {
                denied[trackKey(track)] = code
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

    /** Returns the first undelivered position after a complete response, or null to close the client. */
    fun transfer(
        track: String,
        start: Long,
        stop: Long,
        length: Long,
        out: OutputStream,
        open: (Long) -> HttpURLConnection,
    ): Long? {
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
            var writing = false
            try {
                connection = open(next)
                connection.connectTimeout = budget.toInt()
                connection.readTimeout = budget.toInt()
                when (val code = connection.responseCode) {
                    200, 206 -> {
                        val complete = body(connection, code, next, stop, length, ::cancelled) { block, count ->
                            // A failed write may have delivered an unknown prefix. Never retry that socket.
                            writing = true
                            out.write(block, 0, count)
                            out.flush()
                            writing = false
                            next += count
                            lastProgress = nowMs()
                        }
                        return if (complete) next else null
                    }
                    408, 500, 502, 503, 504 -> Unit
                    else -> {
                        refusals.record(track, code)
                        return null
                    }
                }
            } catch (_: IOException) {
                if (writing) return null
                if (next > stop) return next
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

    private fun body(
        connection: HttpURLConnection, status: Int, start: Long, stop: Long, length: Long,
        cancelled: () -> Boolean, send: (ByteArray, Int) -> Unit,
    ): Boolean {
        val range = connection.getHeaderField("Content-Range")
        val last = if (range != null) {
            val fields = CONTENT_RANGE.matchEntire(range.trim())?.groupValues ?: return false
            if (fields[1].toLongOrNull() != start || fields[3].toLongOrNull() != length) return false
            fields[2].toLongOrNull()?.takeIf { it in start..stop } ?: return false
        } else if (status == 200) stop else return false
        val size = (last - start + 1).toInt()
        val declared = connection.getHeaderField("Content-Length")
        if (declared != null && declared.trim().toLongOrNull() != size.toLong()) return false

        // Keep large upstream windows, but feed the player promptly. An unframed 200 still needs
        // exact EOF validation before the first byte. Always withhold the final block until EOF.
        val data = ByteArray(if (range == null && declared == null) size else minOf(size, BLOCK_SIZE))
        connection.inputStream.use { input ->
            var remaining = size
            while (remaining > 0) {
                val count = minOf(remaining, data.size)
                var offset = 0
                while (offset < count) {
                    if (cancelled()) return false
                    val read = input.read(data, offset, count - offset)
                    if (read <= 0) throw EOFException()
                    offset += read
                }
                if (cancelled()) return false
                if (remaining == count && (input.read() != -1 || cancelled())) return false
                send(data, count)
                remaining -= count
            }
        }
        return true
    }

    companion object {
        const val WINDOW_SIZE = 1_048_576
        private const val MAX_ATTEMPTS = 4
        private const val BLOCK_SIZE = 16 * 1024
        private const val TIMEOUT_MS = 20_000L
        private const val MAX_WINDOW_MS = 90_000L
        private val CONTENT_RANGE = Regex("bytes ([0-9]+)-([0-9]+)/([0-9]+)", RegexOption.IGNORE_CASE)
    }
}

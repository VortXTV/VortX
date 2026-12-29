package com.vortx.android.trailer

import java.io.EOFException
import java.io.IOException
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

internal class TrailerWindowReader(private val waitMs: (Long) -> Unit = { Thread.sleep(it) }) {
    private val refusals = TrailerRefusals()
    fun denial(track: String): Int? = refusals.denial(track)

    fun read(
        track: String,
        start: Long,
        stop: Long,
        length: Long,
        open: () -> HttpURLConnection,
    ): ByteArray? {
        if (start < 0 || stop < start || stop >= length || stop - start >= WINDOW_SIZE) return null
        val started = System.nanoTime()
        fun remainingMs() = TIMEOUT_MS - ((System.nanoTime() - started) / 1_000_000L).toInt()
        for (attempt in 1..MAX_ATTEMPTS) {
            if (Thread.currentThread().isInterrupted || denial(track) != null) return null
            val budget = remainingMs()
            if (budget <= 0) return null
            var connection: HttpURLConnection? = null
            try {
                connection = open()
                connection.connectTimeout = budget
                connection.readTimeout = budget
                when (val code = connection.responseCode) {
                    200, 206 -> return body(connection, code, start, stop, length, ::remainingMs)
                    408, 500, 502, 503, 504 -> Unit
                    else -> {
                        refusals.record(track, code)
                        return null
                    }
                }
            } catch (_: IOException) {
                // Only transient transport errors and the statuses above share this window's budget.
            } finally {
                connection?.disconnect()
            }
            val backoff = 300L * attempt
            if (attempt == MAX_ATTEMPTS || remainingMs() <= backoff) return null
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
        remainingMs: () -> Int,
    ): ByteArray? {
        val range = connection.getHeaderField("Content-Range")
        val last = if (range != null) {
            val fields = CONTENT_RANGE.matchEntire(range.trim())?.groupValues ?: return null
            if (fields[1].toLongOrNull() != start || fields[3].toLongOrNull() != length) return null
            fields[2].toLongOrNull()?.takeIf { it in start..stop } ?: return null
        } else if (status == 200) stop else return null
        val size = (last - start + 1).toInt()
        val declared = connection.getHeaderField("Content-Length")
        if (declared != null && declared.trim().toLongOrNull() != size.toLong()) return null
        val data = ByteArray(size)
        connection.inputStream.use { input ->
            var offset = 0
            while (offset < size) {
                if (remainingMs() <= 0 || Thread.currentThread().isInterrupted) return null
                val count = input.read(data, offset, size - offset)
                if (count <= 0) throw EOFException()
                offset += count
            }
            if (remainingMs() <= 0 || input.read() != -1) return null
        }
        return data
    }

    companion object {
        const val WINDOW_SIZE = 1_048_576
        private const val MAX_ATTEMPTS = 4
        private const val TIMEOUT_MS = 20_000
        private val CONTENT_RANGE = Regex("bytes ([0-9]+)-([0-9]+)/([0-9]+)", RegexOption.IGNORE_CASE)
    }
}

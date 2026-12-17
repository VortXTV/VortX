package com.vortx.android.downloads

import java.io.EOFException
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.ProtocolException

/** Negotiate an ordinary file before mutating its saved prefix. The caller owns the accepted connection. */
internal object ProgressiveDownloadHttp {
    private fun release(connection: HttpURLConnection, replacement: InputStream?) {
        try {
            replacement?.close()
        } catch (_: Exception) {
            // Always release the connection as well.
        }
        try {
            connection.disconnect()
        } catch (_: Exception) {
            // A close failure must not mask the transfer outcome.
        }
    }

    class Accepted(
        val connection: HttpURLConnection,
        val range: DownloadTransferPolicy.ContentRange?,
        val progress: DownloadTransferPolicy.ReconciledProgress,
        val eTag: String?,
        private val replacement: InputStream?,
    ) {
        fun close() = release(connection, replacement)
        fun body(): InputStream = replacement ?: connection.inputStream
    }

    fun isDocument(head: ByteArray, size: Int): Boolean {
        val text = String(head, 0, size, Charsets.UTF_8).trimStart { it.isWhitespace() || it == '\uFEFF' }.lowercase()
        return text.startsWith("#extm3u") || text.startsWith("#ext-x-") ||
            text.startsWith("<!doctype") || text.startsWith("<html") ||
            text.startsWith("<?xml") || text.startsWith("<head")
    }

    // Some file hosts return a login page under a generic content type. Read ahead only before
    // replacing a saved prefix. Replay the same bytes from the same response, without another GET.
    private fun checkReplacement(input: InputStream, length: Long?) {
        val head = ByteArray(minOf(64L, length ?: 64L).toInt())
        input.mark(head.size)
        var read = 0
        while (read < head.size) {
            val n = input.read(head, read, head.size - read)
            if (n <= 0) break
            read += n
        }
        if (read == 0 || (length != null && read != head.size)) throw EOFException("Missing replacement bytes")
        if (isDocument(head, read)) throw ProtocolException("Download returned a document or playlist")
        input.reset()
    }

    fun open(
        headers: Map<String, String>?,
        existing: Long,
        knownTotal: Long,
        savedETag: String?,
        checkAccess: () -> Unit,
        newConnection: () -> HttpURLConnection,
    ): Accepted {
        val validator = DownloadTransferPolicy.strongETag(savedETag)
        var offset = DownloadTransferPolicy.resumeOffset(existing, validator)
        while (true) {
            checkAccess()
            val connection = newConnection()
            var accepted = false
            var replacement: InputStream? = null
            try {
                // Keep the add-on's Referer, User-Agent, etc. Only the saved file can select a byte range.
                headers?.forEach { (name, value) ->
                    if (!name.equals("Accept-Encoding", true) && !name.equals("Range", true) &&
                        !name.equals("If-Range", true)) connection.setRequestProperty(name, value)
                }
                connection.setRequestProperty("Accept-Encoding", "identity")
                if (offset > 0) {
                    connection.setRequestProperty("Range", "bytes=$offset-")
                    connection.setRequestProperty("If-Range", checkNotNull(validator))
                }
                val code = connection.responseCode
                checkAccess()
                // An unknown-length prefix may already include the last byte. Only a fresh GET can prove it.
                if (code == 416 && offset > 0 && knownTotal <= 0) {
                    offset = 0
                    continue
                }
                val partial = code == HttpURLConnection.HTTP_PARTIAL
                if (!partial && code != HttpURLConnection.HTTP_OK) {
                    throw DownloadHttpStatusException(code, connection.responseMessage.orEmpty())
                }
                val fields = connection.headerFields
                fun header(name: String): String? {
                    val values = fields.entries.filter { it.key.equals(name, ignoreCase = true) }.flatMap { it.value }
                    if (values.size > 1) throw ProtocolException("Ambiguous $name for download")
                    return values.singleOrNull()?.trim(' ', '\t')
                }
                val encoding = header("Content-Encoding")
                if (encoding != null && !encoding.equals("identity", true)) {
                    throw ProtocolException("Download requires unencoded bytes")
                }
                val type = header("Content-Type")?.substringBefore(';')?.trim()?.lowercase().orEmpty()
                if (type.startsWith("multipart/") || type.endsWith("mpegurl") || type.endsWith("+xml") ||
                    type.endsWith("+json") || type == "text/html" || type == "text/xml" ||
                    type == "application/xml" || type == "application/json") {
                    throw ProtocolException("Download returned a document or playlist")
                }
                val tag = DownloadTransferPolicy.strongETag(header("ETag"))
                if (partial && offset > 0 && !DownloadTransferPolicy.canAppendRange(offset, validator, tag)) {
                    offset = 0
                    continue
                }
                val start = if (partial) offset else 0L
                val previous = if (start > 0) knownTotal else 0L
                val rawRange = header("Content-Range")
                val length = header("Content-Length")?.let { value ->
                    value.toLongOrNull()?.takeIf { it > 0 && value.all { c -> c in '0'..'9' } }
                        ?: throw ProtocolException("Invalid download length")
                }
                val range = if (partial) {
                    DownloadTransferPolicy.contentRangeForResume(rawRange, start, previous)
                        ?: throw ProtocolException("Download range did not match the requested bytes")
                } else {
                    if (rawRange != null) throw ProtocolException("Unexpected range on a full download")
                    null
                }
                if (range != null && length != null && !DownloadTransferPolicy.hasExactRangeBodyLength(range, length)) {
                    throw ProtocolException("Download length disagrees with the range")
                }
                val total = DownloadTransferPolicy.representationTotal(range, length ?: -1L)
                val progress = DownloadTransferPolicy.reconcileProgress(total, previous, partial, start)
                    ?: throw ProtocolException("Download total does not match the saved file")
                if (existing > 0 && start == 0L) {
                    replacement = connection.inputStream.buffered()
                    val size = range?.let(DownloadTransferPolicy::expectedRangeBodyLength) ?: length
                    checkReplacement(replacement, size)
                    checkAccess()
                }
                accepted = true
                return Accepted(connection, range, progress, tag, replacement)
            } finally {
                if (!accepted) release(connection, replacement)
            }
        }
    }
}

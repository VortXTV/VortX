package com.vortx.android.player.subtitles

import android.net.Uri
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.TransferListener
import java.io.IOException

/** Transport failures invalidate the entire load. Rejection of subtitle
 * metadata alone must not affect the independent playback end evidence. */
internal inline fun <T> Media3EmbeddedReferenceCapture.transport(operation: () -> T): T = try {
    operation()
} catch (error: IOException) {
    failTransport()
    throw error
} catch (error: RuntimeException) {
    failTransport()
    throw error
}

/** Observe ONE original primary response; never alter playback IO, requests, callbacks or credentials. */
@UnstableApi
internal class Media3ReferenceDataSourceFactory(
    private val delegate: DataSource.Factory,
    private val capture: Media3EmbeddedReferenceCapture,
) : DataSource.Factory {
    override fun createDataSource(): DataSource {
        capture.dataSourceCreationStarted()
        val original = capture.transport { delegate.createDataSource() }
        capture.dataSourceCreated(original)
        return Media3ReferenceDataSource(original, capture)
    }
}

@UnstableApi
internal class Media3ReferenceDataSource(
    private val delegate: DataSource,
    private val capture: Media3EmbeddedReferenceCapture,
) : DataSource {
    override fun addTransferListener(transferListener: TransferListener) = delegate.addTransferListener(transferListener)
    override fun getUri(): Uri? = delegate.uri
    override fun getResponseHeaders(): Map<String, List<String>> = delegate.responseHeaders

    override fun open(dataSpec: DataSpec): Long {
        // A URI pointing at a subrange cannot establish a complete original resource from byte zero.
        if (dataSpec.uriPositionOffset != 0L) capture.failTransport()
        val completeRequest = try { requestHasNoRange(dataSpec.httpRequestHeaders) } catch (_: Exception) { false }
        if (!completeRequest) capture.failTransport()
        capture.responseOpened(delegate, dataSpec.position, dataSpec.length)
        val result = capture.transport { delegate.open(dataSpec) }
        // A position-zero request may still return only part of an entity. Never certify it.
        // Inspection failure belongs to OPTIONAL capture; the successful playback result survives.
        val completeResponse = try {
            coversSuffix(delegate.responseHeaders, dataSpec.position, result)
        } catch (_: Exception) {
            false
        }
        if (completeResponse) capture.responseOpenSucceeded(delegate)
        else capture.failTransport()
        return result
    }

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int =
        capture.transport { delegate.read(buffer, offset, length) }

    override fun close() {
        capture.responseClosed(delegate)
        capture.transport { delegate.close() }
    }

    private fun requestHasNoRange(headers: Map<*, *>?): Boolean {
        if (headers == null || headers.size > MAX_HEADER_FIELDS) return false
        return headers.all { (name, value) ->
            name is String && name.length <= MAX_HEADER_NAME_CHARS && value is String &&
                !name.trim().equals("Range", ignoreCase = true)
        }
    }

    // An internal index seek can legitimately reopen from a non-zero position.
    // Verify the entire remaining range when the server supplies one. The
    // extractor independently checks that the entity length never changes.
    internal fun coversSuffix(headers: Map<*, *>?, position: Long, length: Long): Boolean {
        if (headers == null || headers.size > MAX_HEADER_FIELDS || position < 0L) return false
        var ranged = false
        for ((name, values) in headers) {
            if (name !is String || name.length > MAX_HEADER_NAME_CHARS ||
                values !is List<*> || values.size > MAX_HEADER_VALUES || values.any { it !is String }) return false
            if (!name.trim().equals("Content-Range", ignoreCase = true)) continue
            if (ranged || position == 0L || length <= 0L) return false
            ranged = true
            val value = values.singleOrNull() as? String ?: return false
            val (start, stop, total) = range.matchEntire(value)?.destructured ?: return false
            val size = total.toLongOrNull() ?: return false
            if (start.toLongOrNull() != position || size <= position || size - position != length ||
                stop.toLongOrNull() != size - 1L) return false
        }
        return true
    }

    private companion object {
        val range = Regex("""(?i)bytes ([0-9]{1,19})-([0-9]{1,19})/([0-9]{1,19})""")
        const val MAX_HEADER_FIELDS = 256
        const val MAX_HEADER_VALUES = 64
        const val MAX_HEADER_NAME_CHARS = 256
    }
}

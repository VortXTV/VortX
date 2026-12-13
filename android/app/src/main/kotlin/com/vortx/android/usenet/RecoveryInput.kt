package com.vortx.android.usenet

import java.io.InputStream
import java.security.MessageDigest

/** The independent digest is entered by the viewer. No URI or filename crosses JNI. */
internal class RecoveryInput(val original: ByteArray, val parity: ByteArray, val digest: String) : AutoCloseable {
    fun valid() = original.size in 1..LIMIT && parity.size in 1..LIMIT &&
        validDigest(digest) && parity.size >= 64 && parity.starts(PAR2)

    fun allowance(disk: Pair<Long?, Long?>): Pair<Long, Long>? {
        val free = disk.second?.takeIf { it > 0 } ?: return null
        val requested = minOf(disk.first ?: MAX_WORK_BYTES, MAX_WORK_BYTES, free / 2)
        return if (requested > 0 && requested >= 2L * original.size) requested to free else null
    }

    fun verifiedContainer(bytes: ByteArray): String? {
        if (bytes.size != original.size || !validDigest(digest)) return null
        val actual = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
        if (actual != digest) return null
        return when {
            bytes.size >= 12 && bytes.starts("ftyp".toByteArray(), 4) -> "mp4"
            bytes.size >= 12 && bytes.starts(EBML) -> "mkv"
            else -> null
        }
    }

    override fun close() {
        original.fill(0)
        parity.fill(0)
    }

    companion object {
        const val LIMIT = 8 * 1024 * 1024
        private const val MAX_WORK_BYTES = 40L * 1024 * 1024
        private val PAR2 = "PAR2\u0000PKT".toByteArray()
        private val EBML = byteArrayOf(0x1a, 0x45, 0xdf.toByte(), 0xa3.toByte())
        private fun ByteArray.starts(prefix: ByteArray, offset: Int = 0) =
            size >= offset + prefix.size && prefix.indices.all { this[offset + it] == prefix[it] }

        fun validDigest(text: String) = text.length == 64 &&
            text.all { it in "0123456789abcdef" } && text.any { it != '0' }

        /** An unknown length cannot authorise an unbounded read. Check for a lying size either way. */
        fun read(stream: InputStream, length: Long, current: () -> Boolean): ByteArray {
            require(length in 1L..LIMIT.toLong() && current())
            val data = ByteArray(length.toInt())
            try {
                var offset = 0
                while (offset < data.size) {
                    check(current())
                    val count = stream.read(data, offset, minOf(64 * 1024, data.size - offset))
                    check(count > 0)
                    offset += count
                }
                check(current() && stream.read() < 0)
                return data
            } catch (failure: Throwable) {
                data.fill(0)
                throw failure
            }
        }
    }
}

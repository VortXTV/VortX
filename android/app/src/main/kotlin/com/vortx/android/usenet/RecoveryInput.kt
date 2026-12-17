package com.vortx.android.usenet

import java.io.InputStream
import java.security.MessageDigest

/** The reader must check the exact original length before reading any file bytes. */
internal typealias RecoveryDocuments = (acceptsLength: (Long) -> Boolean) -> RecoveryInput?

/** The independent digest is entered by the viewer. No URI or filename crosses JNI. */
internal class RecoveryInput(val original: ByteArray, val parity: ByteArray, val digest: String) : AutoCloseable {
    fun valid() = original.size in 1..LIMIT && parity.size in 1..LIMIT &&
        validDigest(digest) && parity.size >= 64 && parity.starts(PAR2)

    fun allowance(disk: Pair<Long?, Long?>) = allowance(original.size.toLong(), disk)

    class Verified(val bytes: ByteArray, val container: String, val digest: String) : AutoCloseable {
        override fun close() = bytes.fill(0)
    }

    fun verifiedContainer(bytes: ByteArray): String? {
        if (bytes.size != original.size || !validDigest(digest)) return null
        if (hash(bytes) != digest) return null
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
        val requirements = "Use a raw MP4 or MKV at its original length. Archive entries cannot be repaired. " +
            "The source must have a verified start and confirmed missing parts. " +
            "Choose a matching PAR2 file and supply the original video’s SHA-256. " +
            "Each local file can be up to ${LIMIT / (1024 * 1024)} MiB."
        private const val MAX_WORK_BYTES = 40L * 1024 * 1024
        private val PAR2 = "PAR2\u0000PKT".toByteArray()
        private val EBML = byteArrayOf(0x1a, 0x45, 0xdf.toByte(), 0xa3.toByte())
        private fun ByteArray.starts(prefix: ByteArray, offset: Int = 0) =
            size >= offset + prefix.size && prefix.indices.all { this[offset + it] == prefix[it] }

        fun allowance(length: Long, disk: Pair<Long?, Long?>): Pair<Long, Long>? {
            if (length !in 12L..LIMIT.toLong()) return null
            val free = disk.second?.takeIf { it > 0 } ?: return null
            val requested = minOf(disk.first ?: MAX_WORK_BYTES, MAX_WORK_BYTES, free / 2)
            return if (requested >= 2L * length) requested to free else null
        }

        private fun hash(bytes: ByteArray) =
            MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

        fun open(
            digest: String, acceptsLength: (Long) -> Boolean, original: () -> ByteArray,
            parity: () -> ByteArray, length: Long,
        ): RecoveryInput? {
            if (!validDigest(digest) || length !in 12L..LIMIT.toLong() || !acceptsLength(length)) return null
            val raw = original()
            var handedOff = false
            try {
                if (raw.size.toLong() != length || hash(raw) == digest || !acceptsLength(length)) return null
                return RecoveryInput(raw, parity(), digest).also { handedOff = true }
            } finally {
                if (!handedOff) raw.fill(0)
            }
        }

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

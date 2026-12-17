package com.vortx.android.usenet

import java.security.MessageDigest

internal sealed interface RecoveryCopy : AutoCloseable

/** Borrow the two picker documents and the reserved destination for exactly one operation.
 * The caller owns the pending copy until both the engine and the final index write finish. */
internal class RecoveryFiles(
    val digest: String,
    private val appUid: Int,
    private val original: () -> Handle,
    private val parity: () -> Handle,
    private val allocate: (Long, () -> Boolean) -> Output?,
    private val save: (String, Long, () -> Boolean) -> Boolean,
) {
    interface Handle : AutoCloseable {
        val number: Int
        fun stamp(): Stamp
        fun readAt(position: Long, bytes: ByteArray, offset: Int, count: Int): Int
    }

    interface Output : Handle {
        fun sync()
        fun prepare(extension: String): Boolean
    }

    data class Stamp(
        val device: Long, val inode: Long, val size: Long,
        val changed: Long, val changeNanos: Long, val modified: Long, val modifiedNanos: Long,
        val permissions: Int, val uid: Int, val links: Long, val regular: Boolean,
        val whole: Boolean, val append: Boolean, val access: Int, val position: Long,
    ) {
        fun sameFile(other: Stamp) = device == other.device && inode == other.inode
        private fun valid() = regular && whole && !append && links == 1L && position == 0L && inode > 0
        fun input() = valid() && access == 0 && (permissions and 0x12) == 0 // O_RDONLY, no group or world write
        fun scratch(appUid: Int) = valid() && uid == appUid && access == 2 && permissions == 0x180 // O_RDWR, 0600
    }

    inner class Pending(
        private val video: Handle, private val raw: Stamp, private val packets: Handle,
        private val parityStamp: Stamp, private val output: Output, private val written: Stamp,
    ) : RecoveryCopy {
        private fun unchanged() = video.stamp() == raw && packets.stamp() == parityStamp

        /** The native lease has been removed and its isolated runtime stopped. Keep all
         * three files open until an independent, bounded readback and the final rename. */
        fun publish(current: () -> Boolean): Boolean {
            if (!current() || !unchanged() || output.stamp() != written) return false
            output.sync()
            val header = ByteArray(12)
            val extension = try {
                if (!output.readFully(0, header, header.size)) return false
                RecoveryInput.container(header) ?: return false
            } finally {
                header.fill(0)
            }
            if (!current() || output.stamp() != written || !output.prepare(extension)) return false
            // Selecting the correct reclaim name can change ctime, but never mtime or identity.
            val ready = output.stamp()
            if (written.copy(changed = ready.changed, changeNanos = ready.changeNanos) != ready) return false
            fun live() = current() && unchanged() && output.stamp() == ready
            if (!live() || !output.matches(raw.size, extension, current) || !live()) return false
            return save(extension, raw.size, ::live)
        }

        override fun close() = release(output, packets, video)
    }

    fun recover(
        accepts: (Long) -> Boolean, solve: (Long, Int, Int, Int) -> Boolean,
    ): Pending? {
        if (!RecoveryInput.validDigest(digest)) return null
        val video = original()
        var packets: Handle? = null
        var output: Output? = null
        var handedOff = false
        try {
            val raw = video.stamp()
            if (!raw.input() || raw.size !in 12..MAX_VIDEO || !accepts(raw.size)) return null
            packets = parity()
            val proof = packets.stamp()
            if (!proof.input() || proof.size !in 64..MAX_PARITY || raw.sameFile(proof) ||
                video.number == packets.number || !accepts(raw.size)) return null
            val magic = ByteArray(8)
            try {
                if (!packets.readFully(0, magic, magic.size) || !RecoveryInput.parityHeader(magic)) return null
            } finally {
                magic.fill(0)
            }
            if (!accepts(raw.size)) return null
            output = allocate(raw.size) { accepts(raw.size) } ?: return null
            val empty = output.stamp()
            if (!empty.scratch(appUid) || empty.size != 0L || empty.sameFile(raw) || empty.sameFile(proof) ||
                minOf(video.number, packets.number, output.number) < 0 ||
                output.number == video.number || output.number == packets.number ||
                video.stamp() != raw || packets.stamp() != proof || !accepts(raw.size)) return null
            if (!solve(raw.size, video.number, packets.number, output.number)) return null
            val written = output.stamp()
            if (!written.scratch(appUid) || !written.sameFile(empty) || written.size != raw.size ||
                video.stamp() != raw || packets.stamp() != proof) return null
            return Pending(video, raw, packets, proof, output, written).also { handedOff = true }
        } finally {
            if (!handedOff) release(output, packets, video)
        }
    }

    private fun Handle.readFully(position: Long, bytes: ByteArray, count: Int): Boolean {
        var offset = 0
        while (offset < count) {
            val read = readAt(position + offset, bytes, offset, count - offset)
            if (read !in 1..count - offset) return false
            offset += read
        }
        return true
    }

    private fun Handle.matches(length: Long, extension: String, current: () -> Boolean): Boolean {
        val bytes = ByteArray(256 * 1024)
        val sha = MessageDigest.getInstance("SHA-256")
        try {
            var position = 0L
            while (position < length) {
                val count = minOf(length - position, bytes.size.toLong()).toInt()
                // The full viewer and catalogue lookup is bounded by the read volume.
                // The destination is a private local file and publication checks again.
                if (position % (4L shl 20) == 0L && !current()) return false
                if (!readFully(position, bytes, count)) return false
                if (position == 0L && RecoveryInput.container(bytes) != extension) return false
                sha.update(bytes, 0, count)
                position += count
            }
            return sha.digest().joinToString("") { "%02x".format(it) } == digest
        } finally {
            bytes.fill(0)
        }
    }

    private fun release(vararg handles: Handle?) {
        for (handle in handles) {
            try { handle?.close() } catch (_: Exception) { /* Always release the remaining grants. */ }
        }
    }

    companion object {
        const val MAX_VIDEO = 16L shl 30
        const val MAX_PARITY = 512L shl 20
        // An untouched cache preference leaves the engine's 2 GiB default in force.
        const val DEFAULT_CACHE = 2L shl 30

        class Budget(val admission: Long, val outstanding: Long)

        // Admission leaves half the volume free. Only one file is actually materialised.
        fun budget(length: Long): Budget? = if (length in 12..MAX_VIDEO) Budget(2L * length, length) else null

        fun allowance(length: Long, disk: Pair<Long?, Long?>): Pair<Long, Long>? {
            val free = disk.second ?: return null
            val demand = budget(length) ?: return null
            if (free < demand.admission || (disk.first ?: DEFAULT_CACHE) < length) return null
            return length to free
        }
    }
}

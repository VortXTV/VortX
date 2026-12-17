package com.vortx.android.usenet

import java.security.MessageDigest

internal sealed interface RecoveryCopy : AutoCloseable

/** Borrow the selected picker documents and the reserved destination for exactly one operation.
 * The caller owns the pending copy until both the engine and the final index write finish. */
internal class RecoveryFiles(
    val digest: String,
    private val appUid: Int,
    private val original: () -> Handle,
    parity: List<() -> Handle>,
    private val allocate: (Long, () -> Boolean) -> Output?,
    private val save: (String, Long, () -> Boolean) -> Boolean,
) {
    private val volumes = parity.toList()
    val volumeCount get() = volumes.size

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

    class Input(val file: Handle) {
        val number = file.number
        val stamp = file.stamp()
        fun unchanged() = file.number == number && file.stamp() == stamp
    }

    inner class Pending(
        private val inputs: List<Input>, private val output: Output, private val outputNumber: Int,
        private val written: Stamp,
    ) : RecoveryCopy {
        private fun unchanged() = output.number == outputNumber && inputs.all { it.unchanged() }

        /** The isolated runtime has stopped. Keep every file open through readback and rename. */
        fun publish(current: () -> Boolean): Boolean {
            val raw = inputs.first().stamp
            if (!current() || !unchanged() || output.stamp() != written) return false
            output.sync()
            val header = ByteArray(12)
            val extension = try {
                if (!output.readFully(0, header, header.size)) return false
                RecoveryInput.container(header) ?: return false
            } finally {
                header.fill(0)
            }
            if (!current() || !unchanged() || output.stamp() != written || !output.prepare(extension)) return false
            // Selecting the correct reclaim name can change ctime, but never mtime or identity.
            val ready = output.stamp()
            if (written.copy(changed = ready.changed, changeNanos = ready.changeNanos) != ready) return false
            fun live() = current() && unchanged() && output.stamp() == ready
            if (!live() || !output.matches(raw.size, extension, current) || !live()) return false
            return save(extension, raw.size, ::live)
        }

        override fun close() = release(output, inputs.map { it.file })
    }

    fun recover(
        accepts: (Long) -> Boolean, solve: (Long, Int, IntArray, Int) -> Boolean,
    ): Pending? {
        if (!RecoveryInput.validDigest(digest) || volumeCount !in 1..MAX_VOLUMES) return null
        val borrowed = mutableListOf<Handle>()
        val inputs = mutableListOf<Input>()
        fun take(file: Handle): Input? {
            if (borrowed.any { it === file }) return null
            borrowed.add(file) // Release on failure even when inspecting the handle throws.
            val held = Input(file)
            if (held.number < 0 || !held.stamp.input() ||
                inputs.any { it.number == held.number || it.stamp.sameFile(held.stamp) }) return null
            inputs.add(held)
            return held
        }
        var output: Output? = null
        var handedOff = false
        try {
            val video = take(original()) ?: return null
            val size = video.stamp.size
            if (size !in 12..MAX_VIDEO || !accepts(size)) return null
            var remaining = MAX_PARITY
            for (open in volumes) {
                val part = take(open()) ?: return null
                if (part.stamp.size !in 64L..remaining || !accepts(size)) return null
                remaining -= part.stamp.size
            }
            // Admit the full set before reading even a header. No joining or staging of packets.
            val magic = ByteArray(8)
            try {
                for (index in 1..volumeCount) {
                    val part = inputs[index]
                    if (!part.unchanged() || !part.file.readFully(0, magic, magic.size) ||
                        !RecoveryInput.parityHeader(magic)) return null
                }
            } finally {
                magic.fill(0)
            }
            if (!accepts(size)) return null
            val scratch = allocate(size) { accepts(size) } ?: return null
            if (borrowed.any { it === scratch }) return null
            output = scratch
            val target = output.number
            val empty = output.stamp()
            if (target < 0 || !empty.scratch(appUid) || empty.size != 0L ||
                inputs.any { it.number == target || it.stamp.sameFile(empty) || !it.unchanged() } ||
                output.number != target || !accepts(size)) return null
            val descriptors = IntArray(volumeCount) { inputs[it + 1].number }
            if (!solve(size, video.number, descriptors, target)) return null
            val written = output.stamp()
            if (output.number != target || !written.scratch(appUid) || !written.sameFile(empty) ||
                written.size != size || !inputs.all { it.unchanged() }) return null
            return Pending(inputs, output, target, written).also { handedOff = true }
        } finally {
            if (!handedOff) release(output, borrowed)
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

    private fun release(output: Output?, handles: List<Handle>) {
        for (handle in listOfNotNull(output) + handles.asReversed()) {
            try { handle.close() } catch (_: Exception) { /* Always release the remaining grants. */ }
        }
    }

    companion object {
        const val MAX_VIDEO = 16L shl 30
        const val MAX_VOLUMES = 32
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

package com.vortx.android.downloads

import com.vortx.android.model.DownloadRecord
import java.io.File
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.StandardOpenOption.READ
import java.security.MessageDigest

/** Counts actual bytes in validated files, independent of a time filter or queued transfers. */
internal class OfflineInventory(val sizes: Map<DownloadRecord, Long>, val free: Long?) {
    val bytes = sizes.values.sum()
}

/** Rename-stable receipt for a verified private file. Never persist a path or media bytes.
 * A directory entry with the same name and length is insufficient to open or remove a copy. */
internal object OfflineFile {
    private fun identity(file: File, size: Long): String {
        val path = file.toPath()
        val attrs = Files.readAttributes(path, "unix:dev,ino,uid,mode,nlink,size,creationTime,lastModifiedTime", NOFOLLOW_LINKS)
        check(Files.isRegularFile(path, NOFOLLOW_LINKS) && (attrs["nlink"] as Number).toLong() == 1L &&
            (attrs["size"] as Number).toLong() == size)
        return listOf(attrs["dev"], attrs["ino"], attrs["uid"], attrs["mode"], size,
            attrs["creationTime"], attrs["lastModifiedTime"]).joinToString("|")
    }

    fun witness(file: File, size: Long): String? = runCatching {
        val before = identity(file, size)
        val hash = MessageDigest.getInstance("SHA-256")
        // Check both ends to catch overwrites on filesystems with coarse timestamp resolution.
        // No decoder or unbounded read is needed to render the list.
        FileChannel.open(file.toPath(), READ, NOFOLLOW_LINKS).use { source ->
            val buffer = ByteBuffer.allocate(minOf(4096L, size).toInt())
            fun sample(position: Long) {
                source.position(position)
                buffer.clear()
                while (buffer.hasRemaining()) check(source.read(buffer) > 0)
                hash.update(buffer.array())
            }
            sample(0)
            if (size > buffer.capacity()) sample(size - buffer.capacity())
        }
        check(before == identity(file, size))
        ServerDownloads.digest(before, hash.digest().contentToString())
    }.getOrNull()

    /** A confirmed missing entry can be forgotten, but no other occupant may be moved or deleted. */
    fun forgetMissing(
        media: File, part: File, staged: File, current: () -> Boolean, replaceIndex: (() -> Boolean) -> Boolean,
    ): Boolean {
        val directory = media.parentFile ?: return false
        fun absent() = current() && Files.isDirectory(directory.toPath(), NOFOLLOW_LINKS) &&
            Files.notExists(media.toPath(), NOFOLLOW_LINKS) && Files.notExists(part.toPath(), NOFOLLOW_LINKS) &&
            Files.notExists(staged.toPath(), NOFOLLOW_LINKS) && !RecoveryStaging.pending(media)
        return absent() && replaceIndex(::absent)
    }

    fun matches(row: DownloadRecord, file: File): Boolean {
        if (row.remoteURL != OfflineSource.MARKER) return true
        val original = row.serverOriginal?.playerFileWitness ?: return false
        return original == witness(file, row.bytesTotal)
    }
}

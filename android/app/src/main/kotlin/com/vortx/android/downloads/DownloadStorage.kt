package com.vortx.android.downloads

import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import java.io.File
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.nio.file.StandardOpenOption.READ
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicBoolean

internal enum class DiskState { COMPLETE, PARTIAL, PENDING, MISSING, UNAVAILABLE }
internal enum class DiskAction { REMOVE, UNDO, PURGE }

/** Measured bytes are file lengths. Only a verified export promises byte-for-byte equality. */
internal data class DownloadFootprint(
    val row: DownloadRecord, val removed: Boolean, val state: DiskState,
    val bytes: Long = 0, val stamp: Map<String, Any>? = null, val partial: Boolean = false,
) {
    // A reclaim rollback renames the original inode, which legitimately changes ctime.
    val witness: String get() = ServerDownloads.digest("bin-v1", row.id, row.localFilename,
        row.contentId, row.videoId, row.serverOriginal?.edition.orEmpty(), partial.toString(),
        stamp?.minus("ctime")?.toSortedMap()?.toString().orEmpty())

    val estimated: Long? get() = row.bytesTotal.takeIf { it > 0 }
    val canRemove get() = state != DiskState.UNAVAILABLE && DownloadStorage.stopped(row)
    val canExport get() = !removed && canRemove && state == DiskState.COMPLETE
    fun stillMatches(directory: File) = state != DiskState.UNAVAILABLE &&
        this == DownloadStorage.review(directory, row, removed)
}

internal data class RemovedDownload(val row: DownloadRecord, val witness: String) {
    fun review(directory: File): DownloadFootprint {
        val entry = DownloadStorage.review(directory, row, removed = true)
        return if (matches(entry)) entry else DownloadFootprint(row, true, DiskState.UNAVAILABLE)
    }

    fun canRestore(media: File, staged: File) = runCatching {
        val stamp = DownloadStorage.stamp(staged, sample = true) ?: return@runCatching false
        OfflineFile.matches(row, staged) && Files.notExists(media.toPath(), NOFOLLOW_LINKS) &&
            Files.notExists(File(media.parentFile, media.name + ".part").toPath(), NOFOLLOW_LINKS) &&
            DownloadFootprint(row, true, DiskState.COMPLETE, stamp = stamp).witness == witness
    }.getOrDefault(false)

    fun matches(entry: DownloadFootprint) = entry.row === row && entry.removed &&
        (entry.witness == witness || entry.state == DiskState.MISSING)
}

internal object DownloadStorage {
    fun stopped(row: DownloadRecord) = row.transferGeneration == null &&
        row.state != DownloadState.DOWNLOADING && row.state != DownloadState.QUEUED

    fun safeIndex(directory: File) = runCatching {
        check(directory.isDirectory && directory.canonicalFile == directory)
        for (name in listOf("index.json", "index.json.new", "index.json.bak")) stamp(File(directory, name))
        true
    }.getOrDefault(false)

    fun stamp(path: File, sample: Boolean = false): Map<String, Any>? {
        val file = path.toPath()
        if (Files.notExists(file, NOFOLLOW_LINKS)) return null
        check(Files.isRegularFile(file, NOFOLLOW_LINKS) && path.canonicalFile == path)
        val fields = "unix:dev,ino,uid,mode,size,nlink,creationTime,ctime,lastModifiedTime"
        val attributes = Files.readAttributes(file, fields, NOFOLLOW_LINKS)
        check((attributes["nlink"] as Number).toLong() == 1L)
        val size = (attributes["size"] as Number).toLong()
        if (!sample || size <= 0L) return attributes
        // Sample only stopped files selected for review. This catches same-size replacement even
        // on media with coarse timestamps. Export still verifies every byte through a fresh handle.
        val digest = MessageDigest.getInstance("SHA-256")
        FileChannel.open(file, READ, NOFOLLOW_LINKS).use { channel ->
            val block = ByteBuffer.allocate(minOf(4096L, size).toInt())
            try {
                for (offset in listOf(0L, size - block.capacity()).distinct()) {
                    channel.position(offset)
                    block.clear()
                    while (block.hasRemaining()) check(channel.read(block) > 0)
                    digest.update(block.array())
                }
            } finally { block.array().fill(0) }
        }
        check(attributes == Files.readAttributes(file, fields, NOFOLLOW_LINKS))
        return attributes + ("sample" to digest.digest().contentToString())
    }

    /** No folder traversal. An ambiguous pair, redirected file or pending transaction stays untouched. */
    fun review(directory: File, row: DownloadRecord, removed: Boolean = false): DownloadFootprint = try {
        if (row.remoteURL == OfflineSource.MARKER) check(OfflineSource.visible(row, OfflineOwner.currentKey()))
        check(directory.name == "Downloads" && directory.isDirectory && directory.canonicalFile == directory &&
            DownloadStore.hasManagedCanonicalIdentity(row))
        val file = File(directory, row.localFilename)
        check(!RecoveryStaging.pending(file) && Files.notExists(File(directory, file.name + ".reclaiming").toPath(), NOFOLLOW_LINKS))
        val media = stamp(file, stopped(row))
        val part = stamp(File(directory, file.name + ".part"), stopped(row))
        check(part == null || media == null && row.state != DownloadState.COMPLETED)
        if (row.serverOriginal != null && row.state == DownloadState.COMPLETED && media != null)
            check(DownloadStore.matchesCompletedMedia(row, file))
        val facts = media ?: part
        val bytes = if (facts == null) 0L else (facts["size"] as Number).toLong()
        val state = when {
            facts == null && (row.state == DownloadState.COMPLETED || row.bytesDone > 0) -> DiskState.MISSING
            facts == null -> DiskState.PENDING
            media != null && row.state == DownloadState.COMPLETED && bytes > 0 &&
                (row.bytesTotal == bytes || row.bytesTotal == 0L && row.serverOriginal == null &&
                    (row.bytesDone == 0L || row.bytesDone == bytes)) -> DiskState.COMPLETE
            else -> DiskState.PARTIAL
        }
        DownloadFootprint(row, removed, state, bytes, facts, partial = part != null)
    } catch (_: Exception) { DownloadFootprint(row, removed, DiskState.UNAVAILABLE) }
}

/** The bin is an index partition. Removing or undoing never moves the media, loses a caption,
 * revives a transfer or changes a playback identity. The caller durably commits before publication. */
internal data class DownloadBin(val active: List<DownloadRecord>, val removed: List<RemovedDownload>) {
    fun change(entry: DownloadFootprint, action: DiskAction): DownloadBin? {
        val row = entry.row
        if (!entry.canRemove || entry.removed != (action != DiskAction.REMOVE)) return null
        if (entry.removed) {
            val item = removed.singleOrNull { it.row.id == row.id } ?: return null
            if (!item.matches(entry) || action == DiskAction.UNDO && item.witness != entry.witness) return null
        } else if (active.singleOrNull { it.id == row.id } !== row) return null
        if ((active + removed.map { it.row }).count { it.id == row.id || it.localFilename == row.localFilename } != 1) return null
        return when (action) {
            DiskAction.REMOVE -> DownloadBin(active.filterNot { it === row }, listOf(RemovedDownload(row, entry.witness)) + removed)
            DiskAction.UNDO -> {
                if (active.any { other ->
                    if (row.serverOriginal != null) row.serverOriginal == other.serverOriginal
                    else !ServerDownloads.scoped(other) && other.videoId == row.videoId
                }) return null
                DownloadBin((active + row).sortedByDescending { it.addedAt }, removed.filterNot { it.row === row })
            }
            DiskAction.PURGE -> DownloadBin(active, removed.filterNot { it.row === row })
        }
    }

    /** The caller holds the store lock. Keep the original inode pinned and use the existing
     * restart tombstone for completed media. A .part is never playable and can stay in place
     * until the verified index replacement. A newly appearing sibling is never ours to erase. */
    fun commit(
        directory: File, entry: DownloadFootprint, action: DiskAction, current: () -> Boolean,
        save: (DownloadBin, () -> Boolean) -> Boolean,
    ): DownloadBin? {
        val next = change(entry, action) ?: return null
        fun observed() = current() && entry.stillMatches(directory)
        if (!observed() || !DownloadStorage.safeIndex(directory)) return null
        if (action != DiskAction.PURGE || entry.stamp == null) {
            val persisted = if (entry.stamp == null) {
                val media = File(directory, entry.row.localFilename)
                OfflineFile.forgetMissing(media, File(directory, media.name + ".part"),
                    File(directory, media.name + ".reclaiming"), ::observed) { absent -> save(next, absent) }
            } else save(next, ::observed)
            if (!persisted) return null
            var accepted = false
            try {
                accepted = observed()
                return next.takeIf { accepted }
            } finally {
                if (!accepted) check(save(this) { true })
            }
        }
        val media = File(directory, entry.row.localFilename)
        val part = File(directory, media.name + ".part")
        val tombstone = File(directory, media.name + ".reclaiming")
        val target = if (entry.partial) part else media
        val staged = if (entry.partial) part else tombstone
        fun owns() = runCatching {
            // A rename changes ctime. All other fields, including the device and inode, must match.
            val actual = DownloadStorage.stamp(staged, sample = true) ?: return@runCatching false
            if (entry.partial) actual == entry.stamp else actual - "ctime" == entry.stamp - "ctime"
        }.getOrDefault(false)
        fun ready() = current() && DownloadManager.storageBindingCurrent(entry.row) && owns() &&
            (entry.row.serverOriginal == null || entry.row.state != DownloadState.COMPLETED ||
                DownloadStore.matchesCompletedMedia(entry.row, staged)) &&
            Files.notExists(media.toPath(), NOFOLLOW_LINKS) &&
            Files.notExists((if (entry.partial) tombstone else part).toPath(), NOFOLLOW_LINKS) &&
            !RecoveryStaging.pending(media)
        return FileChannel.open(target.toPath(), READ, NOFOLLOW_LINKS).use {
            if (!observed()) return@use null
            if (!entry.partial) Files.move(target.toPath(), staged.toPath(), ATOMIC_MOVE)
            var persisted = false
            var deleted = false
            try {
                if (!ready()) return@use null
                persisted = save(next, ::ready)
                if (!persisted || !ready()) return@use null
                Files.delete(staged.toPath())
                deleted = true
                next
            } finally {
                if (!deleted) {
                    try {
                        if (persisted) check(save(this) { true })
                    } finally {
                        // Even a second index failure must not strand an unindexed reclaim target.
                        if (!entry.partial && owns() && Files.notExists(media.toPath(), NOFOLLOW_LINKS))
                            Files.move(staged.toPath(), media.toPath(), ATOMIC_MOVE)
                    }
                }
            }
        }
    }
}

/** A protected operation never waits for a decoder on the UI thread. New mounts racing
 * a mutation must acquire their reservation before rechecking the live playback admission. */
internal object DownloadReaders {
    private val readers = mutableMapOf<String, Int>()
    private val changing = mutableSetOf<String>()

    @Synchronized fun acquire(id: String): AutoCloseable? {
        if (id in changing) return null
        readers[id] = readers.getOrDefault(id, 0) + 1
        val released = AtomicBoolean()
        return AutoCloseable {
            if (released.compareAndSet(false, true)) synchronized(this) {
                val count = readers.getValue(id)
                if (count == 1) readers.remove(id) else readers[id] = count - 1
            }
        }
    }

    @Synchronized fun busy(id: String) = id in readers || id in changing

    fun <T> exclusive(id: String, operation: () -> T): T? {
        synchronized(this) { if (busy(id) || !changing.add(id)) return null }
        return try { operation() } finally { synchronized(this) { changing.remove(id) } }
    }
}

package com.vortx.android.downloads

import java.io.DataInputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.nio.file.StandardOpenOption.CREATE_NEW
import java.nio.file.StandardOpenOption.READ
import java.nio.file.StandardOpenOption.WRITE
import java.nio.file.attribute.BasicFileAttributes
import java.security.MessageDigest

/** Use the existing reclaim protocol for interruption safety. Until the index records
 * the verified container, both possible private names remain disposable tombstones. */
internal class RecoveryStaging(
    private val mp4: File, private val mkv: File, private val owns: (File) -> Boolean,
) : AutoCloseable {
    private var path = mp4

    fun owned() = owns(path)
    fun prepare(extension: String): Boolean {
        val target = when (extension) {
            "mp4" -> mp4
            "mkv" -> mkv
            else -> return false
        }
        if (!owned()) return false
        if (target != path) {
            if (!Files.notExists(target.toPath(), NOFOLLOW_LINKS)) return false
            Files.move(path.toPath(), target.toPath(), ATOMIC_MOVE)
            path = target
        }
        return owned()
    }

    override fun close() {
        if (owned()) Files.deleteIfExists(path.toPath())
    }

    companion object {
        const val PENDING_SUFFIX = ".repair-pending"
        private fun marker(media: File) = File(media.parentFile, media.name + PENDING_SUFFIX).toPath()

        /** An unresolved write can never vouch for bytes found at the final filename. */
        fun pending(media: File) = !Files.notExists(marker(media), NOFOLLOW_LINKS)

        // Bind the receipt to both physical inodes and the destination. A rename may change
        // ctime, so keep separate proofs for the staging and final names. No video bytes,
        // checksum, document URI or provider identifier is written into this receipt.
        private fun identity(file: File, media: File, markerKey: Any, exact: Boolean): ByteArray {
            val path = file.toPath()
            val attrs = Files.readAttributes(path,
                "unix:dev,ino,uid,mode,nlink,size,creationTime,lastModifiedTime,ctime", NOFOLLOW_LINKS)
            check(Files.isRegularFile(path, NOFOLLOW_LINKS) && (attrs["nlink"] as Number).toLong() == 1L)
            val values = listOf(markerKey, media.name, attrs["dev"], attrs["ino"], attrs["uid"], attrs["mode"],
                attrs["size"], attrs["creationTime"], attrs["lastModifiedTime"], if (exact) attrs["ctime"] else null)
            return MessageDigest.getInstance("SHA-256").digest(values.joinToString("|").toByteArray())
        }

        /** Called only for a managed UUID with no published row. Never infer ownership
         * from the name or length alone. An ambiguous marker keeps that name quarantined. */
        fun cleanInterrupted(media: File, staged: File, indexCleared: Boolean) {
            val path = marker(media)
            val key = fileKey(path.toFile()) ?: return
            try {
                val receipt = ByteArray(64)
                DataInputStream(Files.newInputStream(path, READ, NOFOLLOW_LINKS)).use {
                    it.readFully(receipt)
                    if (it.read() != -1) return
                }
                fun matches(file: File): Boolean {
                    if (fileKey(path.toFile()) != key || !Files.isRegularFile(file.toPath(), NOFOLLOW_LINKS)) return false
                    val expected = if (file == staged) receipt.copyOfRange(0, 32) else receipt.copyOfRange(32, 64)
                    return identity(file, media, key, file == staged).contentEquals(expected)
                }
                val owned = listOf(staged, media).singleOrNull(::matches) ?: return
                if (!matches(owned)) return
                Files.delete(owned.toPath())
                if (indexCleared && Files.notExists(staged.toPath(), NOFOLLOW_LINKS) &&
                    Files.notExists(media.toPath(), NOFOLLOW_LINKS)) {
                    sync(media.parentFile ?: return)
                    if (fileKey(path.toFile()) == key) Files.delete(path)
                }
            } catch (_: Exception) {
                // An unreadable, linked or substituted entry cannot authorise cleanup.
            }
        }

        fun fileKey(file: File) = runCatching {
            Files.readAttributes(file.toPath(), BasicFileAttributes::class.java, NOFOLLOW_LINKS)
                .takeIf { it.isRegularFile }?.fileKey()
        }.getOrNull()

        private fun sync(directory: File) {
            FileChannel.open(directory.toPath(), READ).use { it.force(true) }
        }

        /** Install and sync the marker before attempting any index write. A failed index
         * restore keeps the marker for hydration, even if another file has appeared. */
        fun commit(
            staged: File, media: File, part: File, size: Long, current: () -> Boolean,
            writeIndex: () -> Boolean, rollback: () -> Boolean, syncDirectory: (File) -> Unit = ::sync,
        ): Boolean {
            fun ready() = current() && Files.isRegularFile(staged.toPath(), NOFOLLOW_LINKS) &&
                staged.length() == size && Files.notExists(media.toPath(), NOFOLLOW_LINKS) &&
                Files.notExists(part.toPath(), NOFOLLOW_LINKS)
            if (!ready()) return false
            val path = marker(media)
            val directory = media.parentFile ?: return false
            return runCatching {
                FileChannel.open(path, CREATE_NEW, WRITE, NOFOLLOW_LINKS).use { held ->
                    // Holding the exclusive creation handle prevents inode reuse while the
                    // index is being replaced. Never unlink a later occupant of this name.
                    val key = fileKey(path.toFile()) ?: return@use false
                    fun ours() = fileKey(path.toFile()) == key
                    var attempted = false
                    var moved = false
                    try {
                        val stagedProof = identity(staged, media, key, true)
                        val finalProof = identity(staged, media, key, false)
                        val record = ByteBuffer.wrap(stagedProof + finalProof)
                        while (record.hasRemaining()) check(held.write(record) > 0)
                        held.force(true)
                        syncDirectory(directory)
                        if (!ours() || !ready()) return@use false
                        attempted = true
                        if (!writeIndex() || !ours() || !ready() ||
                            !identity(staged, media, key, true).contentEquals(stagedProof)) return@use false
                        Files.move(staged.toPath(), media.toPath(), ATOMIC_MOVE)
                        moved = true
                        syncDirectory(directory)
                        ours() && identity(media, media, key, false).contentEquals(finalProof) && Files.deleteIfExists(path)
                    } finally {
                        if (!moved && (!attempted || rollback())) {
                            if (attempted) syncDirectory(directory)
                            if (ours()) Files.deleteIfExists(path)
                        }
                    }
                }
            }.getOrDefault(false)
        }
    }
}

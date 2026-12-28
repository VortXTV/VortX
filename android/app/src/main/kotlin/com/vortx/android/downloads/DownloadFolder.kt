package com.vortx.android.downloads

import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.net.Uri
import android.os.Build
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.system.Os
import android.system.OsConstants
import android.system.StructStat
import android.webkit.MimeTypeMap
import com.vortx.android.ui.isDocumentPicker
import java.io.InputStream
import java.util.UUID

/** One temporary folder grant. Never open a server, infer a filesystem path, enumerate
 * the directory, replace an existing selection or retain the returned URI. */
internal object DownloadFolder {
    private const val AUTHORITY = "com.android.externalstorage.documents"

    fun intent() = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
        putExtra(Intent.EXTRA_LOCAL_ONLY, true)
        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
    }

    fun available(context: Context) = runCatching {
        intent().resolveActivity(context.packageManager).isDocumentPicker()
    }.getOrDefault(false)

    @Suppress("DEPRECATION")
    private fun parent(context: Context, tree: Uri): Uri {
        require(tree.scheme == "content" && tree.authority == AUTHORITY && tree.fragment == null && tree.query == null &&
            tree.pathSegments.size == 2 && DocumentsContract.isTreeUri(tree))
        val system = ApplicationInfo.FLAG_SYSTEM or ApplicationInfo.FLAG_UPDATED_SYSTEM_APP
        val provider = checkNotNull(context.packageManager.resolveContentProvider(AUTHORITY, 0))
        require((provider.applicationInfo.flags and system) != 0)
        val id = DocumentsContract.getTreeDocumentId(tree)
        require(DownloadExport.allowedFolder(id))
        return DocumentsContract.buildDocumentUriUsingTree(tree, id)
    }

    private fun identity(fd: ParcelFileDescriptor) = Os.fstat(fd.fileDescriptor).also {
        check(OsConstants.S_ISREG(it.st_mode) && it.st_nlink == 1L)
    }

    private fun StructStat.sameFile(other: StructStat) = st_dev == other.st_dev && st_ino == other.st_ino

    private fun StructStat.unchanged(other: StructStat) = sameFile(other) && st_size == other.st_size &&
        st_ctime == other.st_ctime && st_mtime == other.st_mtime &&
        (Build.VERSION.SDK_INT < 27 || st_ctim.tv_nsec == other.st_ctim.tv_nsec && st_mtim.tv_nsec == other.st_mtim.tv_nsec)

    private class Document(
        val held: ParcelFileDescriptor, val open: () -> ParcelFileDescriptor,
    ) : DownloadExport.Output {
        val initial = identity(held)
        private var synced: StructStat? = null
        private var position = 0L
        private val fd get() = held.fileDescriptor

        override fun available(): Long {
            val stats = Os.fstatvfs(fd)
            if (stats.f_frsize <= 0 || stats.f_bavail <= 0 || stats.f_bavail > Long.MAX_VALUE / stats.f_frsize) return 0
            return stats.f_bavail * stats.f_frsize
        }

        override fun write(buffer: ByteArray, count: Int) {
            var offset = 0
            while (offset < count) {
                val written = Os.pwrite(fd, buffer, offset, count - offset, position)
                check(written > 0)
                offset += written
                position += written
            }
        }

        override fun sync() {
            Os.fsync(fd)
            synced = identity(held)
        }

        override fun size(): Long {
            val stamp = identity(held)
            check(initial.sameFile(stamp) && synced?.unchanged(stamp) != false)
            return stamp.st_size
        }

        override fun reopen(): InputStream {
            val read = open()
            try {
                check(synced?.unchanged(identity(read)) == true)
                return ParcelFileDescriptor.AutoCloseInputStream(read)
            } catch (error: Exception) {
                read.close()
                throw error
            }
        }
    }

    /** The receipt deliberately contains no URI or original title. The move is a separately
     * approved, reversible bin change and is never attempted for an incomplete copy. */
    data class Result(val name: String, val moved: Boolean)

    fun export(
        context: Context, tree: Uri, entry: DownloadFootprint, current: () -> Boolean,
        approved: () -> Boolean, move: (() -> Boolean)?, progress: (Int) -> Unit,
    ): Result {
        val row = entry.row
        fun live() = current() && DownloadStore.record(row.id) === row
        fun matches() = live() && entry.stillMatches(DownloadStore.downloadsDirectory()) && approved() && live()
        check(entry.canExport && matches())
        val parent = parent(context, tree)
        val resolver = context.contentResolver
        val extension = row.localFilename.substringAfterLast('.')
        val name = "VortX-" + UUID.randomUUID().toString() + "." + extension
        val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension) ?: "application/octet-stream"
        val receipt = checkNotNull(DownloadReaders.acquire(row.id)).use {
            check(matches())
            val child = checkNotNull(DocumentsContract.createDocument(resolver, parent, mime, name))
            check(child.authority == AUTHORITY && child.scheme == "content" && child.query == null && child.fragment == null &&
                DocumentsContract.getTreeDocumentId(child) == DocumentsContract.getTreeDocumentId(tree) &&
                DownloadExport.exactChild(DocumentsContract.getDocumentId(parent), name, DocumentsContract.getDocumentId(child)) &&
                child == DocumentsContract.buildDocumentUriUsingTree(tree, DocumentsContract.getDocumentId(child)))
            fun open() = checkNotNull(resolver.openFileDescriptor(child, "r"))
            checkNotNull(resolver.openFileDescriptor(child, "rw")).use { held ->
                val output = Document(held, ::open)
                check(output.initial.st_size == 0L)
                var verified = false
                try {
                    check(matches())
                    DownloadExport.copy(DownloadStore.fileFor(row), entry.bytes, output, ::live, progress)
                    check(matches() && output.size() == entry.bytes)
                    open().use { check(identity(held).unchanged(identity(it))) }
                    check(live())
                    verified = true
                    child to identity(held)
                } finally {
                    // On cancellation clear only our new inode. Never follow a path to a changed occupant.
                    if (!verified) try {
                        Os.ftruncate(held.fileDescriptor, 0)
                        open().use { if (output.initial.sameFile(identity(it))) DocumentsContract.deleteDocument(resolver, child) }
                    } catch (_: Exception) {
                        // The grant may have been revoked. The failure notice asks to check the chosen folder.
                    }
                }
            }
        }
        val moved = move != null && runCatching {
            checkNotNull(resolver.openFileDescriptor(receipt.first, "r")).use {
                matches() && receipt.second.unchanged(identity(it)) && move()
            }
        }.getOrDefault(false)
        return Result(name, moved)
    }
}

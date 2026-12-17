package com.vortx.android.downloads

import android.content.res.AssetFileDescriptor
import android.os.Build
import android.os.ParcelFileDescriptor
import android.system.Os
import android.system.OsConstants
import com.vortx.android.usenet.RecoveryFiles
import java.io.File

/** Keep the original grants open. No filesystem path is inferred from either document URI. */
internal open class RecoveryDocument private constructor(
    private val parcel: ParcelFileDescriptor, private val asset: AssetFileDescriptor?,
) : RecoveryFiles.Handle {
    constructor(asset: AssetFileDescriptor) : this(asset.parcelFileDescriptor, asset)

    override val number get() = parcel.fd
    protected val fd get() = parcel.fileDescriptor

    override fun stamp(): RecoveryFiles.Stamp {
        val stat = Os.fstat(fd)
        val flags = if (Build.VERSION.SDK_INT >= 30) {
            Os.fcntlInt(fd, OsConstants.F_GETFL, 0)
        } else {
            // F_GETFL is only public on Android 11+. Read our own handle flags or decline.
            File("/proc/self/fdinfo/$number").bufferedReader(Charsets.US_ASCII).useLines { lines ->
                lines.take(8).first { it.startsWith("flags:") }.substringAfter(':').trim().toInt(8)
            }
        }
        val whole = asset == null || wholeFile(stat.st_size, asset.startOffset, asset.declaredLength, asset.length)
        val nanoseconds = Build.VERSION.SDK_INT >= 27
        return RecoveryFiles.Stamp(
            stat.st_dev, stat.st_ino, stat.st_size, stat.st_ctime, if (nanoseconds) stat.st_ctim.tv_nsec else 0,
            stat.st_mtime, if (nanoseconds) stat.st_mtim.tv_nsec else 0, stat.st_mode and 0xfff,
            stat.st_uid, stat.st_nlink, OsConstants.S_ISREG(stat.st_mode), whole && (flags and O_PATH) == 0,
            (flags and OsConstants.O_APPEND) != 0, flags and OsConstants.O_ACCMODE,
            Os.lseek(fd, 0, OsConstants.SEEK_CUR),
        )
    }

    override fun readAt(position: Long, bytes: ByteArray, offset: Int, count: Int) =
        Os.pread(fd, bytes, offset, count, position)

    override fun close() {
        if (asset != null) asset.close() else parcel.close()
    }

    private class Scratch(
        parcel: ParcelFileDescriptor, private val stage: RecoveryStaging,
    ) : RecoveryDocument(parcel, null), RecoveryFiles.Output {
        override fun stamp() = super.stamp().also { check(stage.owned()) }
        override fun sync() = Os.fsync(fd)
        override fun prepare(extension: String) = stage.prepare(extension)

        override fun close() {
            try { stage.close() } finally { super.close() }
        }
    }

    companion object {
        private const val O_PATH = 0x200000 // Linux path-only handles have O_RDONLY access bits.

        fun wholeFile(size: Long, start: Long, declared: Long, length: Long) =
            start == 0L && size > 0 && length == size && (declared == AssetFileDescriptor.UNKNOWN_LENGTH || declared == size)

        /** Create a new private inode in Downloads. Renaming its tombstone retains this open handle. */
        fun create(mp4: File, mkv: File): RecoveryFiles.Output {
            val closeOnExec = if (Build.VERSION.SDK_INT >= 27) OsConstants.O_CLOEXEC else 0
            val raw = Os.open(mp4.path, OsConstants.O_RDWR or OsConstants.O_CREAT or OsConstants.O_EXCL or
                OsConstants.O_NOFOLLOW or closeOnExec, 0x180)
            try {
                val initial = Os.fstat(raw)
                val stage = RecoveryStaging(mp4, mkv) { path ->
                    val named = runCatching { Os.lstat(path.path) }.getOrNull()
                    named != null && OsConstants.S_ISREG(named.st_mode) &&
                        initial.st_dev == named.st_dev && initial.st_ino == named.st_ino
                }
                try {
                    return Scratch(ParcelFileDescriptor.dup(raw), stage)
                } catch (failure: Throwable) {
                    stage.close()
                    throw failure
                }
            } finally {
                Os.close(raw)
            }
        }
    }
}

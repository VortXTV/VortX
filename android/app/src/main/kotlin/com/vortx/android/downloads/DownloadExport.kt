package com.vortx.android.downloads

import java.io.DataInputStream
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.StandardOpenOption.READ

/** Never derive a filesystem path from a provider id. The Android adapter only accepts
 * a fresh direct child of the picked local folder and reads it back through a new handle. */
internal object DownloadExport {
    const val MARGIN = 200L * 1024 * 1024
    private val localVolume = Regex("primary|[a-fA-F0-9]{4}-[a-fA-F0-9]{4}|[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}")
    class NoSpace : IOException()

    fun allowedFolder(id: String): Boolean {
        if (id.length !in 1..2048 || id.count { it == ':' } != 1 ||
            !localVolume.matches(id.substringBefore(':'))) return false
        val parts = id.substringAfter(':').split('/')
        return !parts.first().equals("Android", ignoreCase = true) && parts.all { part ->
            part.isNotBlank() && part != "." && part != ".." && part.none {
                it == '\\' || it.isISOControl() || it.category == CharCategory.FORMAT
            }
        }
    }

    fun exactChild(root: String, name: String, id: String) = allowedFolder(root) &&
        name.isNotBlank() && name != "." && name != ".." && '/' !in name && '\\' !in name && id == "$root/$name"

    fun fits(remaining: Long, available: Long) =
        remaining > 0 && available >= remaining && available - remaining >= MARGIN

    interface Output {
        fun available(): Long
        fun size(): Long
        fun write(buffer: ByteArray, count: Int)
        fun sync()
        fun reopen(): InputStream
    }

    /** Bounded buffers even for multi-GB files. Compare a second pass over both complete
     * files, including EOF, after the destination has been flushed. */
    fun copy(
        source: File, expected: Long, output: Output, current: () -> Boolean, progress: (Int) -> Unit = {},
    ) {
        check(current() && expected > 0 && output.size() == 0L && source.length() == expected)
        val bytes = ByteArray(256 * 1024)
        val compare = ByteArray(bytes.size)
        fun input() = DataInputStream(Files.newInputStream(source.toPath(), READ, NOFOLLOW_LINKS))
        try {
            input().use { file ->
                var copied = 0L
                while (copied < expected) {
                    check(current())
                    if (!fits(expected - copied, output.available())) throw NoSpace()
                    val count = minOf(bytes.size.toLong(), expected - copied).toInt()
                    file.readFully(bytes, 0, count)
                    check(current())
                    output.write(bytes, count)
                    copied += count
                    progress((copied.toDouble() / expected * 50).toInt())
                }
                check(current() && file.read() == -1)
            }
            output.sync()
            check(current() && output.size() == expected)
            DataInputStream(output.reopen()).use { destination ->
                input().use { sourceFile ->
                    var verified = 0L
                    while (verified < expected) {
                        check(current())
                        val count = minOf(bytes.size.toLong(), expected - verified).toInt()
                        sourceFile.readFully(bytes, 0, count)
                        destination.readFully(compare, 0, count)
                        for (i in 0 until count) check(bytes[i] == compare[i])
                        verified += count
                        progress(50 + (verified.toDouble() / expected * 49).toInt())
                    }
                    check(sourceFile.read() == -1 && destination.read() == -1)
                }
            }
            check(output.size() == expected && current())
            progress(100)
        } finally {
            bytes.fill(0)
            compare.fill(0)
        }
    }
}

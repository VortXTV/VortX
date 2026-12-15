package com.vortx.android.sources

import android.content.Context
import android.util.AtomicFile
import java.io.DataInputStream
import java.io.File
import java.io.FileNotFoundException
import java.nio.file.Files
import java.nio.file.LinkOption

/** Issued by the current, admitted detail request. A newer request, even for the same ID, retires it. */
class AnimeReleaseAccess internal constructor(
    internal val viewer: String,
    internal val target: String,
    internal val request: SourceRequestFence.Token,
    internal val current: () -> Boolean,
)

/** Each profile has a private file outside backup, account sync and the playback settings store. */
internal object AnimeReleaseStore {
    private fun file(context: Context, access: AnimeReleaseAccess) =
        AtomicFile(File(context.noBackupFilesDir, "anime-picks-" + access.viewer))

    @Synchronized fun read(context: Context, access: AnimeReleaseAccess): AnimeReleaseList? {
        if (!access.current()) return null
        return try {
            val file = file(context, access)
            val list = try {
                file.openRead().use { input ->
                    val size = input.channel.size()
                    if (size !in 1L..AnimeReleaseList.MAX_CHARS.toLong()) return null
                    val bytes = ByteArray(size.toInt())
                    DataInputStream(input).readFully(bytes)
                    if (input.read() != -1) return null
                    AnimeReleaseList.decode(String(bytes, Charsets.US_ASCII))
                }
            } catch (_: FileNotFoundException) {
                if (listOf("", ".bak", ".new").all {
                    Files.notExists(File(file.baseFile.path + it).toPath(), LinkOption.NOFOLLOW_LINKS)
                }) AnimeReleaseList.EMPTY else null
            }
            list?.takeIf { access.current() }
        } catch (_: Exception) { null }
    }

    @Synchronized fun replace(context: Context, access: AnimeReleaseAccess, expected: AnimeReleaseList, next: AnimeReleaseList): Boolean {
        if (read(context, access) != expected || !access.current()) return false
        return try {
            val file = file(context, access)
            if (next == AnimeReleaseList.EMPTY) {
                if (!access.current()) return false
                file.delete()
            } else {
                val bytes = next.encode()
                if (AnimeReleaseList.decode(bytes) != next) return false
                val output = file.startWrite()
                try {
                    output.write(bytes.toByteArray(Charsets.US_ASCII))
                    check(access.current())
                    file.finishWrite(output)
                } catch (failure: Exception) {
                    file.failWrite(output)
                    throw failure
                }
            }
            read(context, access) == next
        } catch (_: Exception) { false }
    }
}

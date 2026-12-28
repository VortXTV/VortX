package com.vortx.android.ui.library

import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

private val publication = Any()
private var deletionEpoch = 0L

// Native playback carries a scoped principal. The roster and profile cleanup use the bare ID.
internal fun seriesMixAccount(principal: String, rosterId: String): String? {
    val canonical = runCatching { UUID.fromString(rosterId).toString() }.getOrNull() ?: return null
    return rosterId.takeIf { it.equals(canonical, ignoreCase = true) && principal == "account.$canonical" }
}

internal fun seriesMixFile(root: File, account: String, profile: String): File {
    require(account.isNotBlank() && profile.isNotBlank())
    val viewer = "${account.length}:$account${profile.length}:$profile"
    val digest = MessageDigest.getInstance("SHA-256").digest(viewer.toByteArray()).toHexString()
    return File(File(root, "series-mixes"), digest)
}

private fun File.pending() = File(parentFile, "$name.pending")

internal fun forgetSeriesMixes(root: File, account: String, profile: String) {
    synchronized(publication) {
        deletionEpoch++
        val file = seriesMixFile(root, account, profile)
        file.pending().delete()
        file.delete()
    }
}

/** One bounded local book per viewer. Never overwrite a corrupt, newer or concurrently edited book. */
internal class SeriesMixStore(private val file: () -> File) {
    suspend fun read(): List<SeriesMix> = withContext(Dispatchers.IO) {
        val source = file()
        if (!source.exists()) return@withContext emptyList()
        require(source.length() in 1..65536)
        DataInputStream(source.inputStream().buffered()).use { input ->
            require(input.readInt() == VERSION)
            val count = input.readUnsignedByte()
            require(count <= SeriesMix.LIMIT)
            val mixes = List(count) {
                val name = input.readUTF()
                val cursor = input.readByte().toInt()
                val size = input.readUnsignedByte()
                require(size in 2..SeriesMix.LIMIT && cursor in -1 until size)
                val shows = List(size) {
                    val id = input.readUTF()
                    val mode = MixMode.valueOf(input.readUTF())
                    val last = if (input.readBoolean()) MixPoint(input.readInt(), input.readInt()) else null
                    MixShow(id, mode, last)
                }
                SeriesMix(name, shows, shows.getOrNull(cursor)?.key)
            }
            require(input.read() == -1 && mixes.distinctBy { it.name.lowercase() }.size == count)
            mixes
        }
    }

    suspend fun replace(before: List<SeriesMix>, after: List<SeriesMix>, current: () -> Boolean): Boolean =
        writer.withLock {
            require(after.size <= SeriesMix.LIMIT && after.distinctBy { it.name.lowercase() }.size == after.size)
            val epoch = synchronized(publication) { deletionEpoch }
            if (!current() || read() != before || !current()) return@withLock false
            withContext(Dispatchers.IO) {
                val target = file()
                val directory = requireNotNull(target.parentFile)
                check(directory.isDirectory || directory.mkdirs())
                val temp = target.pending()
                try {
                    DataOutputStream(temp.outputStream().buffered()).use { out ->
                        out.writeInt(VERSION)
                        out.writeByte(after.size)
                        after.forEach { mix ->
                            out.writeUTF(mix.name)
                            out.writeByte(mix.shows.indexOfFirst { it.key == mix.lastShow })
                            out.writeByte(mix.shows.size)
                            mix.shows.forEach { show ->
                                out.writeUTF(show.key)
                                out.writeUTF(show.mode.name)
                                out.writeBoolean(show.last != null)
                                show.last?.let { out.writeInt(it.season); out.writeInt(it.number) }
                            }
                        }
                    }
                    currentCoroutineContext().ensureActive()
                    // Roster checks can take account locks. Keep them outside the file publication lock.
                    if (!current()) return@withContext false
                    synchronized(publication) {
                        if (epoch != deletionEpoch) return@withContext false
                        Files.move(temp.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
                        true
                    }
                } finally {
                    temp.delete()
                }
            }
        }

    private companion object {
        const val VERSION = 1
        val writer = Mutex()
    }
}

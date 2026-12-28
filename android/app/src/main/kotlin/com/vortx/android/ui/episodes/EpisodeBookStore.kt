package com.vortx.android.ui.episodes

import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

private const val FORMAT = 1
private const val LIMIT = 20_000
private val writer = Mutex()
private val publication = Any()
private val changes = MutableStateFlow(0L)
internal val episodeBookChanges = changes.asStateFlow()

private fun episodeFile(root: File, account: String, profile: String): File {
    require(account.isNotBlank() && profile.isNotBlank())
    return File(File(root, "episode-labels"), episodeDigest("${account.length}:$account${profile.length}:$profile"))
}

private fun File.pending() = File(parentFile, "$name.pending")

internal fun forgetEpisodeBook(root: File, account: String, profile: String) = synchronized(publication) {
    val file = episodeFile(root, account, profile)
    file.pending().delete()
    file.delete()
    changes.value++
}

/** No account IDs, titles, source links or history in the device-only file. */
internal class EpisodeBookStore(root: File, account: String, profile: String) {
    private val file = episodeFile(root, account, profile)

    suspend fun read(): EpisodeBook = withContext(Dispatchers.IO) { readSnapshot() }

    /** Shared with the off-main queue admission check. */
    internal fun readSnapshot(): EpisodeBook {
        if (!file.exists()) return EpisodeBook()
        require(file.length() in 1..(12L + LIMIT * 76L))
        return DataInputStream(file.inputStream().buffered()).use { input ->
            require(input.readInt() == FORMAT)
            fun flag() = when (input.readUnsignedByte()) {
                0 -> false
                1 -> true
                else -> error("Invalid episode preference")
            }
            fun rule() = EpisodeRule(flag(), flag())
            val recap = rule()
            val filler = rule()
            val size = input.readInt()
            require(size in 0..LIMIT)
            val labels = mutableMapOf<EpisodeKey, WholeKind>()
            repeat(size) {
                val series = input.readUTF()
                require(series.length == 64 && series.all { it in '0'..'9' || it in 'a'..'f' })
                val key = EpisodeKey(series, input.readInt(), input.readInt(), flag())
                require(key.season > 0 && key.number > 0 && (!key.absolute || key.season == 1))
                require(labels.put(key, WholeKind.entries[input.readUnsignedByte()]) == null)
            }
            require(input.read() == -1)
            EpisodeBook(recap, filler, labels)
        }
    }

    suspend fun save(before: EpisodeBook, after: EpisodeBook, current: () -> Boolean): Boolean = writer.withLock {
        val version = changes.value
        if (after.labels.size > LIMIT || !current() || read() != before) return@withLock false
        withContext(Dispatchers.IO) {
            val pending = file.pending()
            val reset = after == EpisodeBook()
            try {
                if (!reset) {
                    val directory = requireNotNull(file.parentFile)
                    check(directory.isDirectory || directory.mkdirs())
                    DataOutputStream(pending.outputStream().buffered()).use { out ->
                        out.writeInt(FORMAT)
                        for (rule in listOf(after.recap, after.filler)) {
                            out.writeBoolean(rule.hide)
                            out.writeBoolean(rule.omit)
                        }
                        out.writeInt(after.labels.size)
                        for ((key, kind) in after.labels) {
                            out.writeUTF(key.series)
                            out.writeInt(key.season)
                            out.writeInt(key.number)
                            out.writeBoolean(key.absolute)
                            out.writeByte(kind.ordinal)
                        }
                    }
                }
                val operation = currentCoroutineContext()
                operation.ensureActive()
                if (!current()) return@withContext false
                // Profile deletion can hold the roster lock. Never call back into it while publishing.
                synchronized(publication) {
                    operation.ensureActive()
                    if (changes.value != version) return@withContext false
                    if (reset) Files.deleteIfExists(file.toPath())
                    else Files.move(pending.toPath(), file.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
                    changes.value++
                    true
                }
            } finally {
                pending.delete()
            }
        }
    }
}

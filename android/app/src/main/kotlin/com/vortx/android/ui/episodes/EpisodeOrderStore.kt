package com.vortx.android.ui.episodes

import com.vortx.android.model.AlternateOrder
import com.vortx.android.model.EpisodeNumbering
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

private val orderWriter = Mutex()
private val orderPublication = Any()
@Volatile private var orderVersion = 0L

private fun viewerFolder(root: File, account: String, profile: String): File {
    require(account.isNotBlank() && profile.isNotBlank())
    return File(File(root, "episode-numbering"), episodeDigest("${account.length}:$account${profile.length}:$profile"))
}

internal fun forgetEpisodeOrders(root: File, account: String, profile: String) = synchronized(orderPublication) {
    val folder = viewerFolder(root, account, profile)
    folder.listFiles()?.forEach { it.delete() }
    folder.delete()
    orderVersion++
    Unit
}

/** Only digests and positions in the verified order are retained, under noBackupFilesDir. */
internal class EpisodeOrderStore(
    root: File, account: String, profile: String, private val proof: EpisodeNumbering, binding: String = "",
) {
    private val folder = viewerFolder(root, account, profile)
    private val file = File(folder, episodeDigest("${binding.length}:$binding${proof.source}:${proof.series}"))
    private val pending = File(folder, "${file.name}.pending")
    private fun checksum(payload: ByteArray) = MessageDigest.getInstance("SHA-256").run {
        update(folder.name.toByteArray())
        update(file.name.toByteArray())
        digest(payload)
    }

    private fun encode(book: OrderBook): ByteArray {
        val buffer = ByteArrayOutputStream()
        DataOutputStream(buffer).use { out ->
            out.writeInt(1)
            out.writeUTF(book.stamp)
            out.writeInt(book.links.size)
            for (link in book.links) {
                out.writeUTF(link.order.name)
                for (list in listOf(link.provider, link.alternate)) {
                    out.writeInt(list.size)
                    list.forEach { out.writeInt(it) }
                }
            }
        }
        val payload = buffer.toByteArray()
        return payload + checksum(payload)
    }

    suspend fun read(): OrderBook = withContext(Dispatchers.IO) {
        if (Files.notExists(file.toPath())) return@withContext OrderBook()
        require(file.length() in 110..1_000_000L)
        val bytes = file.readBytes()
        val payload = bytes.copyOfRange(0, bytes.size - 32)
        require(checksum(payload).contentEquals(bytes.copyOfRange(payload.size, bytes.size)))
        DataInputStream(payload.inputStream()).use { input ->
            require(input.readInt() == 1)
            val stamp = input.readUTF()
            require(stamp.length == 64 && stamp.all { it in 'a'..'f' || it in '0'..'9' })
            val size = input.readInt()
            require(size in 1..30_000)
            var remaining = 60_000
            fun positions(): List<Int> {
                val count = input.readInt()
                require(count in 1..minOf(10_000, remaining))
                remaining -= count
                return List(count) { input.readInt().also { require(it in 0..9_999) } }
            }
            val links = List(size) { OrderLink(AlternateOrder.valueOf(input.readUTF()), positions(), positions()) }
            require(input.read() == -1)
            OrderBook(stamp, links)
        }
    }

    /** Serialise writers and compare the exact revision again after the UI and metadata checks. */
    suspend fun save(
        before: OrderBook, after: OrderBook, publish: (() -> Unit) -> Boolean = { it(); true },
        recheck: suspend () -> Boolean = { true }, current: () -> Boolean,
    ): Boolean = orderWriter.withLock {
        val version = orderVersion
        if (!current() || read() != before || after == before) return@withLock false
        withContext(Dispatchers.IO) {
            val reset = after == OrderBook()
            val order = proof.orders.keys.firstOrNull() ?: return@withContext false
            if (!reset && (EpisodeOrderReview(proof, order, before).stale ||
                    EpisodeOrderReview(proof, order, after).stale)) return@withContext false
            try {
                if (!reset) {
                    check(folder.isDirectory || folder.mkdirs())
                    pending.writeBytes(encode(after))
                }
                val caller = currentCoroutineContext()
                caller.ensureActive()
                if (!current() || !recheck()) return@withContext false
                // Roster retirement can hold the profile lock. Never re-enter it while publishing.
                var written = false
                publish {
                    synchronized(orderPublication) {
                        caller.ensureActive()
                        if (version == orderVersion) {
                            if (reset) Files.deleteIfExists(file.toPath())
                            else Files.move(pending.toPath(), file.toPath(), StandardCopyOption.ATOMIC_MOVE,
                                StandardCopyOption.REPLACE_EXISTING)
                            orderVersion++
                            written = true
                        }
                    }
                } && written
            } finally {
                pending.delete()
            }
        }
    }
}

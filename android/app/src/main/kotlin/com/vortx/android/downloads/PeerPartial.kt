package com.vortx.android.downloads

import com.vortx.android.engine.PeerDownloadFile
import com.vortx.android.model.DownloadRecord
import java.io.File
import java.lang.ref.WeakReference
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.attribute.BasicFileAttributes
import java.security.MessageDigest
import kotlinx.coroutines.CancellationException
import okhttp3.Response

/** Evidence about bytes already accepted, never a grant to contact peers. Nothing here goes in the index. */
internal class PeerPartial(
    record: DownloadRecord,
    selected: PeerDownloadFile,
    val done: Long,
    val total: Long,
    private val digest: ByteArray,
) {
    private val id = record.id
    private val target = listOf(record.contentId, record.videoId, record.type, record.season, record.episode)
    private val owner = WeakReference(selected.owner)
    private val identity = fingerprint(selected)

    private fun fingerprint(file: PeerDownloadFile) =
        MessageDigest.getInstance("SHA-256").digest("${file.hash}/${file.index}".toByteArray())

    fun matches(row: DownloadRecord, file: PeerDownloadFile) =
        row.id == id && target == listOf(row.contentId, row.videoId, row.type, row.season, row.episode) &&
            row.bytesDone == done && row.bytesTotal == total && done in 1 until total &&
            owner.get() === file.owner && file.owner.isActive && identity.contentEquals(fingerprint(file))

    /** Detect replacement or another write during hashing or the wait for a response. */
    class VerifiedFile(private val part: File, expected: Long) {
        private fun attributes() = Files.readAttributes(part.toPath(), BasicFileAttributes::class.java,
            LinkOption.NOFOLLOW_LINKS)
        private val before = attributes().also { check(it.isRegularFile && it.size() == expected) }

        fun matches(size: Long? = null) = attributes().let {
            it.isRegularFile && it.fileKey() == before.fileKey() && it.size() == (size ?: before.size()) &&
                (size != null || it.lastModifiedTime() == before.lastModifiedTime())
        }
    }

    /** Rebuild the running hash off the manager lock. Android digest providers need not support clone(). */
    fun verify(part: File, running: MessageDigest, current: () -> Boolean): VerifiedFile {
        fun requireCurrent() {
            if (!current()) throw CancellationException("Peer selection expired")
        }
        val verified = VerifiedFile(part, done)
        requireCurrent()
        val original = MessageDigest.getInstance("SHA-256")
        part.inputStream().use { input ->
            val block = ByteArray(128 * 1024)
            var remaining = done
            while (remaining > 0) {
                requireCurrent()
                val n = input.read(block, 0, minOf(block.size.toLong(), remaining).toInt())
                check(n > 0)
                original.update(block, 0, n)
                running.update(block, 0, n)
                remaining -= n
            }
            check(input.read() == -1 && original.digest().contentEquals(digest))
        }
        check(verified.matches())
        requireCurrent()
        return verified
    }

    /** The local file server must return exactly the requested suffix, never a replacement body. */
    fun range(response: Response): DownloadTransferPolicy.ContentRange {
        check(response.code == 206 && response.headers("Transfer-Encoding").isEmpty())
        val count = total - done
        check(response.headers("Content-Length").singleOrNull() == count.toString() &&
            response.body.contentLength() == count)
        return checkNotNull(DownloadTransferPolicy.contentRangeForResume(
            response.headers("Content-Range").singleOrNull(), done, total
        )).also { check(it.totalBytes == total && it.endInclusive == total - 1) }
    }
}

/** Manager lock only. A restored or replaced row, even an equal copy, has no corresponding live selection. */
internal class PeerPartials {
    private val recent = LinkedHashMap<String, Pair<WeakReference<DownloadRecord>, PeerPartial>>()

    fun remember(row: DownloadRecord, proof: PeerPartial?) {
        recent.remove(row.id)
        if (proof == null || !PeerReselection.supports(row)) return
        if (recent.size == 8) recent.remove(recent.keys.first())
        recent[row.id] = WeakReference(row) to proof
    }

    fun match(stopped: DownloadRecord, selected: DownloadRecord, file: PeerDownloadFile): PeerPartial? {
        val (original, proof) = recent[stopped.id] ?: return null
        if (original.get() !== stopped || stopped.contentId != selected.contentId || stopped.videoId != selected.videoId ||
            stopped.type != selected.type || stopped.season != selected.season || stopped.episode != selected.episode ||
            !proof.matches(stopped, file)) return null
        return proof
    }
}

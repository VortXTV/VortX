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

/** Holding the live file selection here would keep an expired viewer and transfer grant alive. */
internal class PeerPartial private constructor(
    record: DownloadRecord,
    selected: PeerDownloadFile,
    val done: Long,
    val total: Long,
    private val prefix: String,
    witness: PeerCheckpoint?,
) {
    constructor(record: DownloadRecord, selected: PeerDownloadFile, done: Long, total: Long,
                digest: ByteArray, witness: PeerCheckpoint? = null) :
        this(record, selected, done, total, PeerCheckpoint.prefix(record.id, digest), witness)

    val checkpoint = witness?.seal(record, selected, done, total, prefix)

    companion object {
        fun restore(row: DownloadRecord, file: PeerDownloadFile, witness: PeerCheckpoint): PeerPartial? {
            val accepted = witness.reopen(row, file) ?: return null
            return PeerPartial(row, file, row.bytesDone, row.bytesTotal, accepted, witness)
        }
    }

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
            check(input.read() == -1 && PeerCheckpoint.prefix(id, original.digest()) == prefix)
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

/** Manager lock only. Only the original object can match either store. Loading an index never grants consent. */
internal class PeerPartials {
    private val recent = LinkedHashMap<String, Pair<WeakReference<DownloadRecord>, PeerPartial>>()

    private val restored = mutableMapOf<String, WeakReference<DownloadRecord>>()

    fun rememberStoppedAtLaunch(row: DownloadRecord) {
        if (row.peerCheckpoint?.let { PeerCheckpoint.eligible(row, it) } == true) {
            restored[row.id] = WeakReference(row)
        }
    }

    fun remember(row: DownloadRecord, proof: PeerPartial?) {
        restored.remove(row.id)
        recent.remove(row.id)
        if (proof == null || !PeerReselection.supports(row)) return
        if (recent.size == 8) recent.remove(recent.keys.first())
        recent[row.id] = WeakReference(row) to proof
    }

    fun has(row: DownloadRecord): Boolean =
        recent[row.id]?.first?.get() === row || restored[row.id]?.get() === row

    fun match(stopped: DownloadRecord, selected: DownloadRecord, file: PeerDownloadFile,
              witness: PeerCheckpoint? = null): PeerPartial? {
        if (stopped.contentId != selected.contentId || stopped.videoId != selected.videoId ||
            stopped.type != selected.type || stopped.season != selected.season || stopped.episode != selected.episode ||
            !file.live()) return null
        val live = recent[stopped.id]
        if (live != null) {
            return live.second.takeIf { live.first.get() === stopped && it.matches(stopped, file) }
        }
        if (witness == null || restored[stopped.id]?.get() !== stopped) return null
        return PeerPartial.restore(stopped, file, witness)
    }
}

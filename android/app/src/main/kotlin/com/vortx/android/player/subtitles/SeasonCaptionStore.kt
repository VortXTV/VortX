package com.vortx.android.player.subtitles

import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.RandomAccessFile
import java.nio.file.Files
import java.security.DigestInputStream
import java.security.DigestOutputStream
import java.security.MessageDigest

private const val SEASON_KEY = "file:season-"
internal fun isSeasonCaptionKey(key: String?): Boolean = key?.startsWith(SEASON_KEY) == true

/**
 * One bounded, atomically replaced season in the app's no-backup directory. The only payloads are
 * canonical SRT copies. A checksum binds all episode identities and bytes to this viewer and season.
 */
internal class SeasonCaptionStore(base: File, owner: String, profile: String, binding: String, private val active: CaptionEpisode) {
    private val viewer = scope(owner, profile)
    private val bound = "$viewer." + hash(binding.also { require(it.isNotBlank()) })
    private val dir = File(base.canonicalFile, DIRECTORY)
    private val file = File(dir, "$bound.${hash(active.series, active.season.toString())}.captions")
    private val key = episodeKey(active)

    class Snapshot internal constructor(
        internal val revision: ByteArray,
        private val keys: Set<String>,
        val active: ViewerSubtitleFile.Result.Loaded?,
    ) {
        val count get() = keys.size
        fun contains(episode: CaptionEpisode) = episodeKey(episode) in keys
    }

    private class Archive(val revision: ByteArray, val entries: Map<String, ByteArray>)

    private fun checksum() = MessageDigest.getInstance("SHA-256").apply { update(file.name.toByteArray()) }

    private fun safe() = dir.canonicalFile == dir && file.canonicalFile == file &&
        !Files.isSymbolicLink(dir.toPath()) && !Files.isSymbolicLink(file.toPath())

    private fun read(activeOnly: Boolean = false): Archive {
        check(safe())
        if (!file.exists()) return Archive(byteArrayOf(), emptyMap())
        check(file.isFile && file.length() in 1..MAX_ARCHIVE_BYTES)
        val digest = checksum()
        val entries = linkedMapOf<String, ByteArray>()
        val revision = ByteArray(CHECKSUM_BYTES)
        DataInputStream(DigestInputStream(file.inputStream().buffered(), digest)).use { input ->
            val count = input.readInt()
            check(count in 1..MAX_ENTRIES)
            var remaining = SeasonCaptionBudget.MAX_BYTES
            val scratch = ByteArray(8192)
            repeat(count) {
                val id = input.readUTF()
                val length = input.readInt()
                check(identifier.matches(id) && id !in entries &&
                    length in 1..minOf(remaining, SubtitleTimingContract.VIEWER_FILE_MAX_BYTES))
                if (activeOnly && id != key) {
                    // Digest the other entries without keeping a season in memory during playback.
                    var left = length
                    while (left > 0) {
                        val n = minOf(left, scratch.size)
                        input.readFully(scratch, 0, n)
                        left -= n
                    }
                    entries[id] = byteArrayOf()
                } else entries[id] = ByteArray(length).also { input.readFully(it) }
                remaining -= length
            }
            val expected = digest.digest()
            input.readFully(revision)
            check(input.read() == -1 && MessageDigest.isEqual(revision, expected))
        }
        return Archive(revision, entries)
    }

    /** Re-open through the same content parser as an individual import. Never mount bytes from disk directly. */
    private fun reopen(bytes: ByteArray): ViewerSubtitleFile.Result.Loaded {
        val file = ViewerSubtitleFile.load(bytes, "SRT") as ViewerSubtitleFile.Result.Loaded
        check(file.format == ViewerSubtitleFile.Format.SRT && file.srtBytes().contentEquals(bytes))
        return file
    }

    private fun forPlayback(bytes: ByteArray): ViewerSubtitleFile.Result.Loaded {
        val loaded = reopen(bytes)
        // The mount ledger keeps variants until player teardown. An individual import of identical text
        // must not grant access to the private season row, or disappear when the saved copy is removed.
        val token = hash(bound, key, loaded.subtitleKey).take(32)
        val identity = "https://season-$token.${ViewerSubtitleFile.IDENTITY_DOMAIN}/"
        return ViewerSubtitleFile.Result.Loaded(loaded.title, SEASON_KEY + token, identity, loaded.format, loaded.cues, bytes)
    }

    /** Run on IO with the original, state-only viewer check. Never adopt an unbound archive. */
    fun retainBinding(current: () -> Boolean) {
        synchronized(lock) {
            if (!safe() || !current()) return@synchronized
            val obsolete = dir.listFiles().orEmpty().filter {
                it.name.startsWith("$viewer.") && !it.name.startsWith("$bound.") && privateCopy(it)
            }
            if (obsolete.isNotEmpty() && current()) {
                deletionGeneration = Any()
                obsolete.forEach { it.delete() }
            }
        }
    }

    fun snapshot(): Snapshot? = try {
        synchronized(lock) {
            if (safe()) dir.listFiles().orEmpty().forEach { stage ->
                if (stage.name.startsWith("$viewer.") && stage.name.endsWith(".pending") &&
                    stage !in writing && stage.isFile && stage.canonicalFile == stage) stage.delete()
            }
        }
        val archive = read(activeOnly = true)
        Snapshot(archive.revision, archive.entries.keys.toSet(), archive.entries[key]?.let(::forPlayback))
    } catch (_: Exception) { null }

    // A reader can keep its old descriptor across a rename. Recheck the on-disk revision under the
    // short publication lock so a concurrent import or profile removal cannot be silently undone.
    private fun matches(expected: Snapshot): Boolean {
        if (!safe()) return false
        if (!file.exists()) return expected.revision.isEmpty()
        if (!file.isFile || file.length() !in CHECKSUM_BYTES.toLong()..MAX_ARCHIVE_BYTES) return false
        return RandomAccessFile(file, "r").use {
            it.seek(it.length() - CHECKSUM_BYTES)
            val revision = ByteArray(CHECKSUM_BYTES)
            it.readFully(revision)
            MessageDigest.isEqual(expected.revision, revision)
        }
    }

    fun save(review: SeasonCaptionReview, expected: Snapshot, current: () -> Boolean): Boolean {
        try {
            val generation = synchronized(lock) { deletionGeneration }
            val picked = review.approved()
            if (!current() || picked.isEmpty() || active !in review.catalogue ||
                picked.keys.any { it.series != active.series || it.season != active.season }) return false
            val archive = read()
            if (!archive.revision.contentEquals(expected.revision)) return false
            val entries = archive.entries.toMutableMap()
            picked.forEach { (episode, bytes) ->
                if (!current()) return false
                entries[episodeKey(episode)] = reopen(bytes).srtBytes()
            }
            if (entries.size > MAX_ENTRIES || entries.values.sumOf { it.size.toLong() } > SeasonCaptionBudget.MAX_BYTES) return false
            if (!safe() || !dir.isDirectory && !dir.mkdir() || !safe()) return false
            val pending = synchronized(lock) {
                File.createTempFile("$bound.", ".pending", dir).also { writing.add(it) }
            }
            try {
                val digest = checksum()
                pending.outputStream().use { stream ->
                    val out = DataOutputStream(DigestOutputStream(stream.buffered(), digest))
                    out.writeInt(entries.size)
                    for ((id, bytes) in entries) {
                        if (!current()) return false
                        out.writeUTF(id)
                        out.writeInt(bytes.size)
                        out.write(bytes)
                    }
                    out.write(digest.digest())
                    out.flush()
                    stream.fd.sync()
                }
                return publish(pending, expected, generation, current)
            } finally {
                discardPending(pending)
            }
        } catch (_: Exception) { return false }
    }

    // Keep both monitor regions outside save's inlined use/early-return cleanup. D8 can
    // otherwise emit an unprotected monitor in the cancellation path, rejected by ART.
    private fun publish(pending: File, expected: Snapshot, generation: Any, current: () -> Boolean): Boolean =
        synchronized(lock) {
            val used = dir.listFiles()?.filter {
                it != file && it.name.startsWith("$viewer.") && it.name.endsWith(".captions")
            }?.sumOf { it.length() } ?: return@synchronized false
            generation === deletionGeneration && used + pending.length() <= MAX_VIEWER_BYTES &&
                pending.canonicalFile == pending && matches(expected) && current() && pending.renameTo(file)
        }

    private fun discardPending(pending: File) {
        synchronized(lock) {
            writing.remove(pending)
            pending.delete()
        }
    }

    fun forget(expected: Snapshot?, current: () -> Boolean): Boolean = try {
        synchronized(lock) {
            // An explicit recovery action must not remove a healthy replacement.
            val unchanged = if (expected == null) safe() && file.isFile && snapshot() == null else matches(expected)
            unchanged && current() && file.delete()
        }
    } catch (_: Exception) { false }

    companion object {
        private const val DIRECTORY = "season-captions"
        private const val CHECKSUM_BYTES = 32
        private const val MAX_ENTRIES = 256
        private const val MAX_ARCHIVE_BYTES = SeasonCaptionBudget.MAX_BYTES + 80L * MAX_ENTRIES + 64
        private const val MAX_VIEWER_BYTES = 128L * 1024 * 1024
        private val identifier = Regex("[0-9a-f]{64}")
        private val lock = Any()
        private val writing = mutableSetOf<File>()
        private var deletionGeneration = Any()

        private fun hash(vararg fields: String): String {
            val framed = fields.joinToString("") { "${it.length}:$it" }
            return MessageDigest.getInstance("SHA-256").digest(framed.toByteArray()).toHexString()
        }

        private fun episodeKey(episode: CaptionEpisode) = with(episode) {
            hash(series, season.toString(), number.toString(), video)
        }

        private fun scope(owner: String, profile: String): String {
            require(owner.isNotBlank() && profile.isNotBlank())
            return hash(owner, profile)
        }

        private fun privateCopy(file: File) =
            (file.name.endsWith(".captions") || file.name.endsWith(".pending")) && file.isFile && file.canonicalFile == file

        fun removeViewer(base: File, owner: String, profile: String) {
            if (owner.isBlank() || profile.isBlank()) return
            removeCopies(base, scope(owner, profile) + ".")
        }

        fun clearAll(base: File) = removeCopies(base, "")

        private fun removeCopies(base: File, prefix: String) {
            runCatching {
                val dir = File(base.canonicalFile, DIRECTORY)
                synchronized(lock) {
                    deletionGeneration = Any()
                    if (dir.canonicalFile != dir) return@synchronized
                    dir.listFiles().orEmpty().forEach { file ->
                        if (file.name.startsWith(prefix) && privateCopy(file)) file.delete()
                    }
                }
            }
        }
    }
}

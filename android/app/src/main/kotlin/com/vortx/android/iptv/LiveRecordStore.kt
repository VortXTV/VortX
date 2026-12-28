package com.vortx.android.iptv

import com.vortx.android.data.ContinueWatchingOwner
import java.io.File
import java.io.FilterInputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.io.RandomAccessFile
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean

internal data class LiveRecordLimits(
    val rollingMs: Long = 30L * 60_000,
    val rollingBytes: Long = 512L * 1024 * 1024,
    val savedBytes: Long = 2L * 1024 * 1024 * 1024,
    val keepMs: Long = 7L * 86_400_000,
)

internal class RecordingFull : IOException()
internal data class LiveRecording(
    val key: String, val started: Long, val durationMs: Long, val station: String, val event: String,
    val episode: String, val bytes: Long,
)

/** Milliseconds on the unmodified local recording. The end is the first playable instant. */
internal data class LiveRecordBreak(val start: Long, val end: Long) {
    companion object {
        fun valid(ranges: List<LiveRecordBreak>, duration: Long): Boolean {
            if (duration <= 0 || ranges.size > 64) return false
            var previous = 0L
            for (range in ranges) {
                if (range.start < previous || range.start >= range.end || range.end >= duration) return false
                previous = range.end
            }
            return true
        }

        fun active(ranges: List<LiveRecordBreak>, position: Long, duration: Long): LiveRecordBreak? =
            if (valid(ranges, duration)) ranges.firstOrNull { position in it.start until it.end } else null
    }
}

/** Private no-backup storage. A new slot after deletion cannot revive an old open handle. */
internal class LiveRecordStore(
    base: File, owner: ContinueWatchingOwner, private val visible: Set<String>,
    internal val limits: LiveRecordLimits = LiveRecordLimits(), private val current: () -> Boolean,
) {
    internal val directory: File

    init {
        require(owner.usesEngineHistory && owner.principal.startsWith("account.") && owner.principal.length > 8 &&
            !owner.principal.equals("account.signed-out", true) && owner.profileId.isNotBlank() &&
            owner.accountSlot.isNotBlank() && visible.all(digest::matches))
        check(current())
        val viewer = guideDigest("${owner.accountSlot.length}:${owner.accountSlot}${owner.principal}")
        val parent = File(File(root(base), guideDigest(owner.profileId)), viewer)
        directory = synchronized(lock) {
            parent.listFiles()?.singleOrNull { it.isDirectory && it.name.startsWith("slot-") }
                ?: File(parent, "slot-${UUID.randomUUID()}").also { check(it.mkdirs()) }
        }
        check(valid())
        if (inUse.compareAndSet(false, true)) {
            try { discardInterrupted() } finally { inUse.set(false) }
        }
    }

    internal fun valid() = current() && directory.isDirectory
    internal fun admits(station: String) = station in visible && valid()

    private fun inventory(now: Long): List<LiveRecording> {
        check(valid())
        val files = directory.listFiles() ?: throw IOException()
        val clips = files.mapNotNull { file ->
            if (!file.isFile || file.extension != "ts") return@mapNotNull null
            val fields = file.nameWithoutExtension.split('_')
            if (fields.size != 6 || !id.matches(fields[0]) || fields.drop(3).any { !digest.matches(it) }) return@mapNotNull null
            val started = fields[1].toLongOrNull()?.takeIf { it > 0 } ?: return@mapNotNull null
            val duration = fields[2].toLongOrNull()?.takeIf { it > 0 } ?: return@mapNotNull null
            val size = file.length()
            if (now - started >= limits.keepMs || size == 0L || size % 188L != 0L) {
                if (valid() && !file.delete() && file.exists()) throw IOException()
                return@mapNotNull null
            }
            LiveRecording(file.name, started, duration, fields[3], fields[4], fields[5], size)
        }
        val notes = files.filter { it.extension == "breaks" && digest.matches(it.nameWithoutExtension) }
        if (notes.isNotEmpty()) {
            val keep = clips.mapTo(hashSetOf(), ::breakFile)
            for (note in notes) if (note !in keep && valid()) note.delete()
        }
        return clips
    }

    fun saved(now: Long): List<LiveRecording> {
        val rows = inventory(now).filter { it.station in visible && it.started <= now }.sortedByDescending { it.started }
        return rows.takeIf { valid() }.orEmpty()
    }

    fun file(clip: LiveRecording, now: Long): File? =
        if (admits(clip.station) && clip in saved(now) && valid()) File(directory, clip.key) else null

    fun delete(clip: LiveRecording, now: Long): Boolean = synchronized(lock) {
        if (file(clip, now)?.delete() != true) return@synchronized false
        breakFile(clip).delete()
        true
    }

    private fun breakFile(clip: LiveRecording) = File(directory, guideDigest(clip.key) + ".breaks")

    /** Separate notes cannot corrupt a saved stream, appear in a playlist or enter an export. */
    fun breaks(clip: LiveRecording, now: Long, replacing: List<LiveRecordBreak>? = null,
               expectedModified: Long? = null, approved: () -> Boolean = { true }): List<LiveRecordBreak> = synchronized(lock) {
        check(approved())
        val source = checkNotNull(file(clip, now))
        val modified = source.lastModified()
        check(modified > 0 && (expectedModified == null || expectedModified == modified))
        val capture = guideDigest(directory.name + clip.key + ":" + clip.bytes + ":" + modified)
        val note = breakFile(clip)
        check(note.canonicalFile == File(directory.canonicalFile, note.name))
        if (replacing != null) {
            require(LiveRecordBreak.valid(replacing, clip.durationMs))
            if (replacing.isEmpty()) {
                check(approved() && valid() && (!note.exists() || note.delete()))
            } else {
                val temp = File.createTempFile("break-", ".part", directory)
                try {
                    temp.bufferedWriter().use { out ->
                        out.write(capture)
                        for (range in replacing) out.write("\n" + range.start + "," + range.end)
                    }
                    check(approved() && admits(clip.station) && source.length() == clip.bytes && source.lastModified() == modified)
                    check(temp.renameTo(note))
                } finally { temp.delete() }
            }
            return@synchronized replacing
        }
        if (!note.isFile || note.length() !in 1..4096L) return@synchronized emptyList()
        val rows = note.readLines()
        if (rows.size !in 2..65 || rows.first() != capture) return@synchronized emptyList()
        val ranges = rows.drop(1).map {
            val values = it.split(',')
            if (values.size != 2) return@synchronized emptyList()
            LiveRecordBreak(values[0].toLongOrNull() ?: return@synchronized emptyList(),
                values[1].toLongOrNull() ?: return@synchronized emptyList())
        }
        ranges.takeIf { valid() && LiveRecordBreak.valid(it, clip.durationMs) }.orEmpty()
    }

    fun buffer(station: String, targetSeconds: Int): Buffer {
        require(admits(station) && targetSeconds in 1..30)
        check(inUse.compareAndSet(false, true))
        return try {
            discardInterrupted()
            Buffer(station, targetSeconds, File(directory, "pending-${UUID.randomUUID()}").also { check(it.mkdir()) })
        } catch (error: Exception) {
            inUse.set(false)
            throw error
        }
    }

    private fun discardInterrupted() {
        directory.listFiles()?.filter { it.name.startsWith("pending-") }?.forEach { check(it.deleteRecursively()) }
    }

    private class Part(val number: Long, val durationMs: Long, val file: File, val bytes: Int)
    private class Capture(val start: Long, val event: String, val episode: String, var available: Long) {
        var duration = 0L
    }

    /** One serial writer. The decoder opens completed immutable files and never sees the remote names. */
    inner class Buffer internal constructor(
        private val station: String, private val targetSeconds: Int, private val folder: File,
    ) : AutoCloseable {
        private val parts = ArrayDeque<Part>()
        private val pending = File(folder, "capture.part")
        private var capture: Capture? = null
        private var bytes = 0L
        @Volatile private var closed = false
        var durationMs = 0L
            private set
        val recording get() = capture != null

        fun start(event: String, episode: String, now: Long) {
            require(digest.matches(event) && digest.matches(episode) && now > 0)
            check(!closed && capture == null && admits(station))
            val remaining = limits.savedBytes - inventory(now).sumOf { it.bytes }
            if (remaining <= 0) throw RecordingFull()
            capture = Capture(now, event, episode, remaining)
        }

        @Synchronized
        fun append(segment: LiveRecordPlaylist.Entry, media: ByteArray) {
            check(!closed && admits(station))
            require(segment.sequence >= 0L && segment.durationMs in 1L..(targetSeconds * 1000L + 499) &&
                (parts.isEmpty() || segment.sequence == parts.last().number + 1) && LiveRecordMedia.accepts(media))
            val copy = capture
            if (media.size > limits.rollingBytes || segment.durationMs > limits.rollingMs ||
                (copy != null && copy.available < media.size)) throw RecordingFull()
            while (bytes + media.size > limits.rollingBytes || durationMs + segment.durationMs > limits.rollingMs) {
                val first = parts.removeFirst()
                check(first.file.delete())
                bytes -= first.bytes
                durationMs -= first.durationMs
            }
            if (folder.usableSpace < 32L * 1024 * 1024 + media.size * 2L) throw RecordingFull()
            val file = File(folder, "${segment.sequence}.ts")
            check(valid())
            file.writeBytes(media)
            check(valid())
            if (copy != null) {
                RandomAccessFile(pending, "rw").use { out ->
                    val end = out.length()
                    out.seek(end)
                    try {
                        out.write(media)
                        check(valid())
                    } catch (error: Exception) {
                        out.setLength(end)
                        throw error
                    }
                }
                copy.available -= media.size
                copy.duration += segment.durationMs
            }
            parts.addLast(Part(segment.sequence, segment.durationMs, file, media.size))
            durationMs += segment.durationMs
            bytes += media.size
        }

        private fun checked(source: InputStream) = object : FilterInputStream(source) {
            private fun verify() { if (closed || !admits(station)) throw IOException() }
            override fun read(): Int { verify(); return super.read() }
            override fun read(bytes: ByteArray, offset: Int, length: Int): Int {
                verify()
                return super.read(bytes, offset, length)
            }
        }

        @Synchronized
        fun open(name: String): InputStream {
            if (closed || !admits(station) || parts.isEmpty()) throw IOException()
            if (name != "index.m3u8") {
                val part = parts.firstOrNull { it.file.name == name } ?: throw IOException()
                if (part.file.length() != part.bytes.toLong()) throw IOException()
                return checked(part.file.inputStream())
            }
            return checked(buildString {
                append("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:$targetSeconds\n")
                append("#EXT-X-MEDIA-SEQUENCE:${parts.first().number}\n")
                for (part in parts) {
                    append("#EXTINF:${part.durationMs / 1000}.${(part.durationMs % 1000).toString().padStart(3, '0')},\n")
                    append("${part.number}.ts\n")
                }
            }.byteInputStream())
        }

        fun finish(): Boolean {
            val done = capture ?: return false
            capture = null
            if (done.duration <= 0 || !admits(station)) {
                if (pending.exists()) check(pending.delete())
                return false
            }
            val key = UUID.randomUUID().toString().replace("-", "").take(16)
            val file = File(directory, "${key}_${done.start}_${done.duration}_${station}_${done.event}_${done.episode}.ts")
            check(pending.renameTo(file))
            if (valid()) return true
            file.delete()
            return false
        }

        @Synchronized
        override fun close() {
            if (closed) return
            closed = true
            try {
                parts.clear()
                check(folder.deleteRecursively())
            } finally {
                inUse.set(false)
            }
        }
    }

    companion object {
        private val lock = Any()
        private val inUse = AtomicBoolean()
        private val id = Regex("[a-f0-9]{16}")
        internal val digest = Regex("[a-f0-9]{64}")
        private fun root(base: File) = File(base, "live-recordings")

        fun retire(base: File, profile: String? = null) {
            val target = if (profile == null) root(base) else File(root(base), guideDigest(profile))
            synchronized(lock) {
                if (target.exists()) target.deleteRecursively()
            }
        }
    }
}

/** Called only for an explicit local export. The caller owns publication and removes incomplete copies. */
internal fun copyLiveRecording(input: InputStream, output: OutputStream, expected: Long, current: () -> Boolean) {
    val bytes = ByteArray(64 * 1024)
    var written = 0L
    while (current()) {
        val read = input.read(bytes)
        if (read == -1) break
        check(current() && written + read <= expected)
        output.write(bytes, 0, read)
        written += read
    }
    check(written == expected && current())
    output.flush()
}

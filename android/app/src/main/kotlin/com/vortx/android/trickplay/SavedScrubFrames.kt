package com.vortx.android.trickplay

import com.vortx.android.model.MediaRef
import com.vortx.android.model.Playable
import com.vortx.android.model.SubtitleRequestMetadata
import com.vortx.android.player.PreviewDensity
import com.vortx.android.player.PreviewShield
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.IOException
import java.security.MessageDigest

private val imdb = Regex("tt[0-9]{6,12}")
private val videoHash = Regex("[0-9a-fA-F]{16}")

/** Require both the selected video ID and independent movie/episode fields to agree. */
internal fun previewVideo(ref: MediaRef, selected: String?): String? {
    val id = when {
        ref.imdb != null && ref.tmdb == null && imdb.matches(ref.imdb) -> ref.imdb
        ref.imdb == null && ref.tmdb != null && ref.tmdb > 0 -> "tmdb:${ref.tmdb}"
        else -> return null
    }
    val expected = if (ref.isSeries) {
        val season = ref.season ?: return null
        val episode = ref.episode ?: return null
        if (season !in 0..9999 || episode !in 1..99999) return null
        "$id:$season:$episode"
    } else {
        if (ref.season != null || ref.episode != null) return null
        id
    }
    return expected.takeIf { it == selected }
}

/** Only catalogue selection or playback attribution may identify a shared preview. */
internal fun verifiedPreviewVideo(playable: Playable, profileId: String?): String? {
    if (profileId.isNullOrBlank()) return null
    val ref = playable.mediaRef ?: return null
    val context = playable.playbackContext
    val video = previewVideo(ref, playable.watchPartyVideoId ?: context?.videoId) ?: return null
    val content = ref.imdb ?: "tmdb:${ref.tmdb}"
    if (context != null && (context.owner.profileId != profileId || context.videoId != video ||
        context.contentId != content || context.type != (if (ref.isSeries) "series" else "movie") ||
        context.season != ref.season || context.episode != ref.episode ||
        ref.isSeries && (!context.hasExplicitSeason || !context.hasExplicitEpisode))) return null
    // Timing-only evidence can veto a contradiction. It cannot supply a missing selection.
    val timing = playable.skipIdentity
    if (timing != null && (timing.videoId != video || timing.metaId != content ||
        timing.season != ref.season || timing.episode != ref.episode)) return null
    return video
}

/** A filename, expiring address or duration bucket cannot establish file identity. */
internal fun replayKey(
    viewerBinding: String, video: String, durationMs: Long, file: SubtitleRequestMetadata,
): String? {
    if (durationMs <= 0) return null
    return replayHasher(viewerBinding, video, file)?.invoke(durationMs)
}

/** One digest per IO lookup, with the original file and profile binding fixed for the whole range. */
private fun replayHasher(viewer: String, video: String, file: SubtitleRequestMetadata): ((Long) -> String)? {
    val hash = file.videoHash ?: return null
    val size = file.videoSize ?: return null
    if (viewer.isBlank() || video.isBlank() || size <= 0 ||
        !videoHash.matches(hash) || hash.all { it == '0' }) return null
    val prefix = "scrub-v1|$viewer|$video|".toByteArray()
    val suffix = "|${hash.lowercase()}|$size".toByteArray()
    val digest = MessageDigest.getInstance("SHA-256")
    return { ms ->
        digest.update(prefix)
        digest.update(ms.toString().toByteArray())
        digest.digest(suffix).toHexString()
    }
}

/** Never invent missing coverage. A cue may continue for a long interval after a sparse capture. */
internal fun coveredPreview(
    cues: List<TrickplayTimelineCue>, targetMs: Long, shield: PreviewShield,
): TrickplayTimelineCue? {
    if (!shield.permitsCommunity || targetMs !in 0 until shield.duration) return null
    val seconds = targetMs / 1_000.0
    val cue = TrickplayTimeline.coveringCue(seconds, cues) ?: return null
    if (seconds - cue.start > 30.0 || cue.end * 1_000.0 > shield.duration) return null
    val first = maxOf(0L, (cue.start * 1_000.0).toLong() - 1_000L)
    val last = maxOf(kotlin.math.ceil(cue.end * 1_000.0).toLong() - 1L, first + 2_000L)
    return cue.takeIf { shield.allows(first, last, shield.duration) }
}

/** App-private, disposable local captures. Scrubs cannot import JPEGs into a new contribution. */
internal class SavedScrubFrames(
    private val directory: File,
    private val key: String,
    private val neighbours: Map<Long, List<String>> = emptyMap(),
) {
    fun read(
        target: Long, shield: PreviewShield, played: Long, density: PreviewDensity, sameInstant: Boolean = false,
        newerThan: Long = -1L,
    ): ByteArray? {
        if (density == PreviewDensity.OFF || target !in 0 until shield.duration) return null
        if (newerThan >= target) return null
        val window = if (sameInstant) 1_000L else density.everyMs + 2_000L
        val earliest = maxOf(0L, newerThan + 1L, target - window)
        // Newest safe frame wins across all matching durations, not just the current key.
        for (bucket in target / SLOT_MS downTo earliest / SLOT_MS) {
            var bestTime = earliest - 1
            var best: ByteArray? = null
            fun probe(candidate: String) {
                if (bestTime == target) return
                val file = File(directory, "$candidate-$bucket.frame")
                val length = file.length()
                if (length !in 9L..(8L + LocalTrickplayFrameCache.MAX_FRAME_BYTES)) return
                try {
                    DataInputStream(file.inputStream().buffered()).use { input ->
                        val time = input.readLong()
                        if (time <= bestTime || time / SLOT_MS != bucket ||
                            !permitsFrame(time, target, shield, played, density)) return
                        val bytes = ByteArray((length - 8).toInt())
                        input.readFully(bytes)
                        if (input.read() == -1) {
                            bestTime = time
                            best = bytes
                        }
                    }
                } catch (_: IOException) {
                    // Evicted, replaced or truncated between the stat and the read.
                }
            }
            probe(key)
            neighbours[bucket]?.forEach(::probe)
            if (best != null) return best
        }
        return null
    }

    fun save(time: Long, bytes: ByteArray, current: () -> Boolean) {
        if (time < 0 || bytes.size !in 1..LocalTrickplayFrameCache.MAX_FRAME_BYTES || !current()) return
        try {
            if (!directory.isDirectory && !directory.mkdirs()) return
            val destination = File(directory, "$key-${time / SLOT_MS}.frame")
            val scratch = File.createTempFile("frame-", ".partial", directory)
            try {
                DataOutputStream(scratch.outputStream().buffered()).use {
                    it.writeLong(time)
                    it.write(bytes)
                }
                if (current() && scratch.renameTo(destination)) account(directory, bytes.size + 8)
            } finally {
                scratch.delete()
            }
        } catch (_: IOException) {
            // No space for optional captures.
        }
    }

    companion object {
        // Open once per verified mount on IO. A hit is read-only, so A near B near C
        // cannot let C borrow from A. Only the original duration is used for matching.
        fun forReplay(
            directory: File, viewer: String, video: String, durationMs: Long, file: SubtitleRequestMetadata,
        ): SavedScrubFrames? {
            if (durationMs !in 500L..Long.MAX_VALUE - 3_000L) return null
            val rounded = (durationMs + 500L) / 1_000L * 1_000L
            val keyAt = replayHasher(viewer, video, file) ?: return null
            val key = "s" + keyAt(rounded)
            val entries = directory.list()?.filter { it.endsWith(".frame") } ?: return SavedScrubFrames(directory, key)
            val keys = entries.mapTo(mutableSetOf()) { it.substringBefore('-') }
            val matches = mutableSetOf<String>()
            for (delta in listOf(-1_000L, 1_000L, -2_000L, 2_000L)) {
                if (rounded + delta <= 0) continue
                val neighbour = keyAt(rounded + delta)
                if ("s$neighbour" in keys) matches += "s$neighbour"
            }
            // Older files hashed the exact millisecond and have no duration header.
            // Compare only those five seconds against the in-memory index, never
            // thousands of file probes or a second search on subsequent scrubs.
            val legacy = keys.filterTo(mutableSetOf()) { it.length == 64 }
            if (legacy.isNotEmpty()) {
                for (ms in maxOf(1L, rounded - 2_500L)..rounded + 2_499L) {
                    val candidate = keyAt(ms)
                    if (legacy.remove(candidate)) matches += candidate
                    if (legacy.isEmpty()) break
                }
            }
            val bySlot = mutableMapOf<Long, MutableList<String>>()
            for (entry in entries) {
                val candidate = entry.substringBefore('-')
                if (candidate !in matches) continue
                val slot = entry.substringAfter('-').removeSuffix(".frame").toLongOrNull() ?: continue
                bySlot.getOrPut(slot) { mutableListOf() }.add(candidate)
            }
            return SavedScrubFrames(directory, key, bySlot)
        }

        private const val SLOT_MS = 5_000L
        private const val MAX_FILES = 1_200
        private const val MAX_BYTES = 32L * 1024 * 1024

        // Conservative accounting includes replacements. Re-scan on first use or near the cap,
        // never on every five-second sample or on the UI thread.
        private var root: File? = null
        private var filesLeft = 0
        private var bytesLeft = 0L

        @Synchronized private fun account(directory: File, size: Int) {
            if (directory == root && filesLeft > 0 && bytesLeft >= size) {
                filesLeft--
                bytesLeft -= size
                return
            }
            val entries = directory.listFiles() ?: return
            var bytes = 0L
            val files = entries.filter { it.extension == "frame" }.onEach { bytes += it.length() }
            var count = files.size
            if (count >= MAX_FILES || bytes >= MAX_BYTES) {
                for ((file, _) in files.map { it to it.lastModified() }.sortedBy { it.second }) {
                    if (count <= MAX_FILES * 3 / 4 && bytes <= MAX_BYTES * 3 / 4) break
                    val length = file.length()
                    if (file.delete()) {
                        bytes -= length
                        count--
                    }
                }
            }
            root = directory
            filesLeft = MAX_FILES - count
            bytesLeft = MAX_BYTES - bytes
        }
    }
}

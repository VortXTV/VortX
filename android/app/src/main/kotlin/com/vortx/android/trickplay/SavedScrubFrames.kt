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
import java.util.TreeMap
import kotlin.math.abs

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

/** Show the nearest indexed picture only if the entire path from it to the cursor is safe. */
internal fun coveredPreview(
    cues: List<TrickplayTimelineCue>, targetMs: Long, shield: PreviewShield,
): TrickplayTimelineCue? {
    if (!shield.permitsCommunity || targetMs !in 0 until shield.duration) return null
    val seconds = targetMs / 1_000.0
    val cue = TrickplayTimeline.nearestIndexedCue(seconds, cues, shield.duration / 1_000.0) ?: return null
    val start = maxOf(0L, (cue.start * 1_000.0).toLong() - 1_000L)
    val first = minOf(targetMs, start)
    val last = maxOf(targetMs, kotlin.math.ceil(cue.end * 1_000.0).toLong() - 1L, start + 2_000L)
    // A longer sheet can straddle the end. Check the whole tile for hidden scenes before clipping.
    if (last >= shield.duration && !shield.timeline.permitsPreview(first, last)) return null
    return cue.takeIf { shield.allows(first, minOf(last, shield.duration - 1L), shield.duration) }
}

/** App-private, disposable local captures. Scrubs cannot import JPEGs into a new contribution. */
internal class SavedScrubFrames(
    private val directory: File,
    private val key: String,
    private val slots: TreeMap<Long, Set<String>> = index(directory.list().orEmpty().asList(), setOf(key)),
) {
    /** Probe the occupied slot under the cursor and the first occupied slot on either side.
     * Sparse recordings may be minutes apart. Never walk every empty five-second slot. */
    fun read(
        target: Long, shield: PreviewShield, played: Long, density: PreviewDensity, sameInstant: Boolean = false,
        closerThan: Long? = null,
    ): ByteArray? = readFrame(target, shield, played, density, sameInstant, closerThan)?.jpeg

    fun readFrame(
        target: Long, shield: PreviewShield, played: Long, density: PreviewDensity, sameInstant: Boolean = false,
        closerThan: Long? = null,
    ): LocalTrickplayFrameCache.Frame? {
        if (density == PreviewDensity.OFF || target !in 0 until shield.duration) return null
        val slot = target / SLOT_MS
        val candidates = synchronized(slots) {
            listOfNotNull(slots[slot]?.let { slot to it }, slots.lowerEntry(slot)?.toPair(), slots.higherEntry(slot)?.toPair())
        }
        var bestTime = closerThan
        var best: LocalTrickplayFrameCache.Frame? = null
        for ((bucket, keys) in candidates) {
            val start = bucket * SLOT_MS
            val distance = maxOf(0L, start - target, target - start - (SLOT_MS - 1))
            if (distance > MAX_PREVIEW_DISTANCE_MS || sameInstant && distance > 1_000L ||
                bestTime?.let { distance > abs(it - target) } == true) continue
            for (candidate in keys) {
                val file = File(directory, "$candidate-$bucket.frame")
                val length = file.length()
                if (length !in 9L..(8L + LocalTrickplayFrameCache.MAX_FRAME_BYTES)) continue
                try {
                    DataInputStream(file.inputStream().buffered()).use { input ->
                        val time = input.readLong()
                        if (time < 0 || time / SLOT_MS != bucket || sameInstant && abs(time - target) > 1_000L ||
                            !permitsFrame(time, target, shield, played, density)) return@use
                        val existing = bestTime
                        if (existing != null && (abs(time - target) > abs(existing - target) ||
                            abs(time - target) == abs(existing - target) && time >= existing)) return@use
                        val bytes = ByteArray((length - 8).toInt())
                        input.readFully(bytes)
                        if (input.read() == -1) {
                            best = LocalTrickplayFrameCache.Frame(time, bytes)
                            if (time == target) return best
                            bestTime = time
                        }
                    }
                } catch (_: IOException) {
                    // Evicted, replaced or truncated between the stat and the read.
                }
            }
        }
        return best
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
                if (current() && scratch.renameTo(destination)) {
                    val slot = time / SLOT_MS
                    synchronized(slots) {
                        slots[slot] = (setOf(key) + slots[slot].orEmpty()).take(MAX_KEYS_PER_SLOT).toSet()
                    }
                    account(directory, bytes.size + 8)
                }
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
            // Verified IMDb and TMDB episode IDs both end in :season:episode.
            val window = previewWindowSeconds(video.count { it == ':' } >= 2)
            if (durationMs !in 500L..Long.MAX_VALUE - (window + 1) * 1_000L) return null
            val rounded = (durationMs + 500L) / 1_000L * 1_000L
            val keyAt = replayHasher(viewer, video, file) ?: return null
            val key = "s" + keyAt(rounded)
            val entries = directory.list()?.filter { it.endsWith(".frame") } ?: return SavedScrubFrames(directory, key)
            val keys = entries.mapTo(mutableSetOf()) { it.substringBefore('-') }
            val matches = mutableSetOf(key)
            val modern = keys.filterTo(mutableSetOf()) { it.length == 65 && it.startsWith('s') && it != key }
            for (second in 1..window) {
                if (modern.isEmpty()) break
                val delta = second * 1_000L
                for (other in longArrayOf(rounded - delta, rounded + delta)) {
                    if (other <= 0L) continue
                    val neighbour = "s" + keyAt(other)
                    if (modern.remove(neighbour)) matches += neighbour
                }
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
            return SavedScrubFrames(directory, key, index(entries, matches))
        }

        private fun index(entries: List<String>, matches: Set<String>): TreeMap<Long, Set<String>> {
            val bySlot = TreeMap<Long, Set<String>>()
            // Keep the closest modern durations first when bounding the keys per slot.
            val priority = matches.withIndex().associate { it.value to it.index }
            for (entry in entries) {
                val candidate = entry.substringBefore('-')
                if (candidate !in matches || !entry.endsWith(".frame")) continue
                val slot = entry.substringAfter('-').removeSuffix(".frame").toLongOrNull() ?: continue
                if (slot !in 0..Long.MAX_VALUE / SLOT_MS) continue
                val keys = bySlot[slot].orEmpty() + candidate
                bySlot[slot] = if (keys.size <= MAX_KEYS_PER_SLOT) keys
                    else keys.sortedBy { priority.getValue(it) }.take(MAX_KEYS_PER_SLOT).toSet()
            }
            return bySlot
        }

        private const val SLOT_MS = 5_000L
        private const val MAX_KEYS_PER_SLOT = 8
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

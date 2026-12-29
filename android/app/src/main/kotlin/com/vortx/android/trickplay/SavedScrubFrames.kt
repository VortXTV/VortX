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
    val hash = file.videoHash ?: return null
    val size = file.videoSize ?: return null
    if (durationMs <= 0 || viewerBinding.isBlank() || video.isBlank() || size <= 0 ||
        !videoHash.matches(hash) || hash.all { it == '0' }) return null
    val value = "scrub-v1|$viewerBinding|$video|$durationMs|${hash.lowercase()}|$size"
    return MessageDigest.getInstance("SHA-256").digest(value.toByteArray()).toHexString()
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
internal class SavedScrubFrames(private val directory: File, private val key: String) {
    fun read(
        target: Long, shield: PreviewShield, played: Long, density: PreviewDensity, sameInstant: Boolean = false,
        newerThan: Long = -1L,
    ): ByteArray? {
        if (density == PreviewDensity.OFF || target !in 0 until shield.duration) return null
        if (newerThan >= target) return null
        val window = if (sameInstant) 1_000L else density.everyMs + 2_000L
        val earliest = maxOf(0L, newerThan + 1L, target - window)
        // At most six direct probes, with no directory scan on a seek.
        for (bucket in target / SLOT_MS downTo earliest / SLOT_MS) {
            val file = File(directory, "$key-$bucket.frame")
            val length = file.length()
            if (length !in 9L..(8L + LocalTrickplayFrameCache.MAX_FRAME_BYTES)) continue
            try {
                DataInputStream(file.inputStream().buffered()).use { input ->
                    val time = input.readLong()
                    if (time < earliest || time / SLOT_MS != bucket ||
                        !permitsFrame(time, target, shield, played, density)) return@use
                    val bytes = ByteArray((length - 8).toInt())
                    input.readFully(bytes)
                    if (input.read() == -1) return bytes
                }
            } catch (_: IOException) {
                // Evicted, replaced or truncated between the stat and the read.
            }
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

    private companion object {
        const val SLOT_MS = 5_000L
        const val MAX_FILES = 1_200
        const val MAX_BYTES = 32L * 1024 * 1024

        // Conservative accounting includes replacements. Re-scan on first use or near the cap,
        // never on every five-second sample or on the UI thread.
        private var root: File? = null
        private var filesLeft = 0
        private var bytesLeft = 0L

        @Synchronized fun account(directory: File, size: Int) {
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

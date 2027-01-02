package com.vortx.android.player.mpv

import com.vortx.android.player.MpvDemuxerCacheState
import com.vortx.android.player.episodeClosingWindowMs
import java.util.Locale
import kotlin.math.abs
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

/** Caller owns subtitleGenerationGate. Native events arrive in FIFO order. */
internal class MpvMetadataLoadIdentity {
    @ConsistentCopyVisibility
    data class Read internal constructor(val generation: Long, val entryID: Long)
    private var generation: Long? = null
    private var expected: Long? = null
    private var clockEntryID: Long? = null
    private var pendingClockStart: Long? = null
    private var started: Long? = null
    private var loaded: Long? = null
    private var uncertain = false
    private var clockUncertain = false
    private var readThrough = false
    private var finalPacket = false
    private var discontinuity = false
    private var inputSeekRevision: Long? = null

    fun begin(generation: Long) {
        this.generation = generation
        readThrough = false
        discontinuity = false
        inputSeekRevision = null
        expected = null; expectClock(null); started = null; loaded = null; uncertain = false
        clockUncertain = false
    }

    fun commandReturned(generation: Long, entryID: Long?, clockFallback: Long? = null) {
        if (this.generation != generation) return
        readThrough = false
        expected = entryID?.takeIf { it >= 0L }
        expectClock(expected ?: clockFallback?.takeIf { it >= 0L })
    }

    private fun expectClock(entryID: Long?) {
        clockEntryID = entryID
        pendingClockStart = entryID?.takeUnless { it == started }
    }

    // Duration can arrive before FILE_LOADED. Only the matching START_FILE opens the clock.
    // A replacement playlist entry can rescue a missing command result for the clock alone.
    fun acceptsClock(generation: Long, playingEntryID: () -> Long? = { null }): Boolean {
        if (this.generation != generation) return false
        val id = clockEntryID ?: return false
        if (clockUncertain) {
            // Overflow may have lost START_FILE. Only a fresh native read restores the clock.
            // Metadata stays uncertain for this generation, even after another FILE_LOADED.
            if (playingEntryID() != id) return false
            clockUncertain = false
            pendingClockStart = null
            started = id
        }
        return started == id
    }

    fun started(entryID: Long) {
        readThrough = false
        started = entryID.takeIf { generation != null && it >= 0L }
        loaded = null
        if (started != null && started == pendingClockStart) {
            pendingClockStart = null
            // After overflow, an untyped END_FILE can belong to the old load. Only a never-started
            // replacement can be reconsidered, and it still needs a fresh native check.
            if (clockEntryID == null) {
                clockEntryID = started
                clockUncertain = true
            }
        }
    }

    fun loaded() { loaded = started }
    fun redirected(parentID: Long, firstID: Long, count: Int) {
        if (parentID != clockEntryID || (!clockUncertain && parentID != started)) return
        val needsNativeCheck = clockUncertain
        ended()
        // The first inserted entry continues this load. Never admit an arbitrary next playlist
        // item or transfer metadata authority to a redirect, even on a second hop.
        expectClock(firstID.takeIf {
            count > 0 && it >= 0 && it != parentID && it <= Long.MAX_VALUE - (count - 1L)
        })
        // A typed redirect survives a lost START_FILE, but cannot itself restore a lost clock.
        clockUncertain = needsNativeCheck
    }

    // A seek over the last frame need never settle. The measured length may bound its
    // destination, but this is neither a picture receipt nor a settled playback clock.
    fun pendingSeekDuration(generation: Long, revision: Long, playing: () -> Long?,
                            property: (String) -> String?): Long? {
        if (!discontinuity || revision != inputSeekRevision) return null
        val read = capture(generation, playing()) ?: return null
        val size = property("file-size")?.toLongOrNull() ?: return null
        val position = property("stream-pos")?.toLongOrNull() ?: return null
        if (size <= 0L || position !in (size - size / 1_000L)..size) return null
        if (property("file-format")?.substringBefore(',')?.trim()?.lowercase(Locale.ROOT) !in SUPPORTED_FORMATS) return null
        val duration = property("duration")?.toDoubleOrNull() ?: return null
        val last = property("demuxer-cache-time")?.toDoubleOrNull() ?: return null
        if (!duration.isFinite() || duration <= 0.0 || !last.isFinite() || last < 0.0 ||
            abs(duration - last) > MAX_TRACK_END_SKEW ||
            position != size && !MpvDemuxerCacheState.atEof(property("demuxer-cache-state"))) return null
        if (!accepts(read, generation, playing()) || !discontinuity || revision != inputSeekRevision) return null
        return (duration * 1_000).toLong().takeIf { it > 0L }
    }

    // Correlate the same entry's native clock, declared duration and read cursor.
    // A demuxer cursor alone cannot establish completion of a truncated file.
    fun observeFileEnd(generation: Long, playing: () -> Long?, property: (String) -> String?) {
        if (discontinuity || readThrough && finalPacket) return
        val read = capture(generation, playing()) ?: return
        val size = property("file-size")?.toLongOrNull() ?: return
        val position = property("stream-pos")?.toLongOrNull() ?: return
        if (size <= 0L || position !in 1L..size) return
        val duration = property("duration")?.toDoubleOrNull() ?: return
        val time = property("time-pos")?.toDoubleOrNull() ?: return
        val readAhead = property("demuxer-cache-time")?.toDoubleOrNull() ?: return
        if (!duration.isFinite() || duration <= 0.0 || !time.isFinite() || !readAhead.isFinite() ||
            time < 0.0 || readAhead < 0.0 || abs(time - readAhead) > MAX_READ_AHEAD_SKEW) return
        val format = property("file-format")?.substringBefore(',')?.trim()?.lowercase(Locale.ROOT) ?: return
        if (format !in SUPPORTED_FORMATS) return
        val trailingIndex = size - position > size / 1_000L
        if (trailingIndex && (format != "mp4" && format != "mov" || size - position > size / 50L)) return
        val longerHeader = abs(duration - time) > MAX_END_SKEW || abs(duration - readAhead) > MAX_END_SKEW
        if (longerHeader || trailingIndex) {
            if (!MpvDemuxerCacheState.atEof(property("demuxer-cache-state"))) return
            // The container can outlast the selected picture and sound.
            // The extra allowance is only for Next. Never promote this gap to a watched mark.
            val mediaEnd = if (longerHeader) {
                val limit = episodeClosingWindowMs((duration * 1000).toLong()) / 1000.0
                if (duration < 600.0 || duration - readAhead !in 0.0..(limit + MAX_TRACK_END_SKEW)) return
                val selectedEnd = selectedMediaEnd(property("track-list"), duration, readAhead) ?: return
                if (duration - selectedEnd !in 0.0..limit) return
                selectedEnd
            } else duration
            if (abs(mediaEnd - time) > MAX_END_SKEW || abs(mediaEnd - readAhead) > MAX_TRACK_END_SKEW) return
        }
        // mpv reports the offset of the last packet sent to a decoder. A whole
        // file can finish a few bytes before its nominal size, especially MKV.
        // Only accept a gap with an exhausted demuxer and the final media clock.
        val atTail = position == size || (!trailingIndex && !longerHeader &&
            abs(duration - readAhead) <= MAX_TRACK_END_SKEW &&
            MpvDemuxerCacheState.atEof(property("demuxer-cache-state")))
        if (accepts(read, generation, playing())) {
            readThrough = true
            finalPacket = atTail
        }
    }

    private fun selectedMediaEnd(raw: String?, duration: Double, readAhead: Double): Double? {
        if (raw == null || raw.length > 256 * 1024) return null
        val tracks = try { JSONArray(raw) } catch (_: JSONException) { return null }
        if (tracks.length() > 1024) return null
        var video: Double? = null
        var audio: Double? = null
        var explained = false
        for (index in 0 until tracks.length()) {
            val track = tracks.optJSONObject(index) ?: return null
            val type = track.opt("type")
            val selected = track.opt("selected") as? Boolean ?: return null
            if (selected && (type == "video" || type == "audio")) {
                if (track.opt("external") != false) return null
                val end = track.declaredEnd() ?: return null
                if (type == "video") {
                    if (video != null || track.opt("image") == true || track.opt("albumart") == true) return null
                    video = end
                } else {
                    if (audio != null) return null
                    audio = end
                }
            } else if ((type == "sub" || type == "audio") && track.opt("external") == false) {
                val end = track.declaredEnd() ?: continue
                if (abs(duration - end) <= MAX_TRACK_END_SKEW) explained = true
            }
        }
        val picture = video ?: return null
        if (!explained) {
            // A late subtitle's length need not reach the header. Without an explanation,
            // require both selected tracks to agree with each other and the native read cursor.
            val sound = audio ?: return null
            if (abs(picture - sound) > MAX_TRACK_END_SKEW || abs(picture - readAhead) > MAX_TRACK_END_SKEW ||
                abs(sound - readAhead) > MAX_TRACK_END_SKEW) return null
        }
        return maxOf(picture, audio ?: 0.0)
    }

    // MP4 reports seconds directly. Matroska commonly carries a per-track HH:MM:SS.nnnnnnnnn tag.
    private fun JSONObject.declaredEnd(): Double? {
        if (has("demux-duration")) return (opt("demux-duration") as? Number)?.toDouble()
            ?.takeIf { it.isFinite() && it > 0.0 }
        val value = optJSONObject("metadata")?.opt("DURATION") as? String ?: return null
        val (hours, minutes, seconds) = DURATION_TAG.matchEntire(value)?.destructured ?: return null
        return (hours.toInt() * 3600 + minutes.toInt() * 60 + seconds.toDouble()).takeIf { it > 0.0 }
    }

    fun readToEnd(generation: Long, revision: Long? = null, requireFinalPacket: Boolean = false) =
        this.generation == generation && !uncertain && readThrough && inputSeekRevision == revision &&
            (!requireFinalPacket || finalPacket)

    fun seek(revision: Long? = null) {
        if (loaded != null) {
            discontinuity = true
            inputSeekRevision = revision
        }
        readThrough = false
    }

    // Only the receipt for this commanded seek can open a fresh sampling window.
    fun settledSeek(generation: Long, revision: Long) {
        if (inputSeekRevision == revision && ownsLoadedEvent(generation)) discontinuity = false
    }

    fun ended(eof: Boolean = false) {
        readThrough = eof && readThrough && !uncertain && expected != null && started == expected && loaded == expected
        if (clockUncertain || (started != null && started == clockEntryID)) {
            clockEntryID = null
            expected = null
        }
        clockUncertain = false
        started = null
        loaded = null
    }

    fun queueOverflow() {
        readThrough = false
        uncertain = true
        clockUncertain = true
        started = null
        loaded = null
    }

    fun retire() { generation = null; expected = null; expectClock(null); ended() }

    // An event can be timed before any native read returns. Metadata still requires the live entry ID.
    fun ownsLoadedEvent(generation: Long): Boolean = !uncertain && this.generation == generation &&
        expected != null && started == expected && loaded == expected

    fun capture(generation: Long, playingEntryID: Long?): Read? {
        val id = expected ?: return null
        if (!ownsLoadedEvent(generation) || playingEntryID != id) return null
        return Read(generation, id)
    }

    fun accepts(read: Read, generation: Long, playingEntryID: Long?): Boolean =
        capture(generation, playingEntryID) == read

    companion object {
        private const val MAX_READ_AHEAD_SKEW = 2.0
        private const val MAX_END_SKEW = 3.0
        private const val MAX_TRACK_END_SKEW = 1.0
        private val DURATION_TAG = Regex("""([0-9]{1,5}):([0-5][0-9]):([0-5][0-9](?:[.][0-9]{1,9})?)""")
        private val SUPPORTED_FORMATS = setOf("matroska", "mkv", "webm", "mov", "mp4", "avi")
    }
}

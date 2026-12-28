package com.vortx.android.player

internal fun allowsPlaybackProblem(
    kids: Boolean?, privatePlayback: Boolean, foreground: Boolean, ownerActive: Boolean,
): Boolean = kids == false && !privatePlayback && foreground && ownerActive

internal enum class ProblemPlayer { PLATFORM, BUILT_IN }
internal enum class ProblemDecoder { HARDWARE, SOFTWARE }
internal enum class ProblemPhase { LOADING, PLAYING, BUFFERING, STALLED, SEEKING, PAUSED, ERROR, ENDED }

/** Only exact categories already verified for the visible playback info sheet. Never retain its rows. */
internal fun problemDecoder(rows: List<Pair<String, String>>): ProblemDecoder? = rows.mapNotNull { (field, value) ->
    when {
        field == "Video decoder mode" && value == "Software" -> ProblemDecoder.SOFTWARE
        field == "Video decoder mode" && value == "Hardware" -> ProblemDecoder.HARDWARE
        field == "Hardware decode" && (value == "mediacodec" || value == "mediacodec-copy") -> ProblemDecoder.HARDWARE
        else -> null
    }
}.distinct().singleOrNull()

/** Short-lived player readings. The load and seek counters are continuity checks only. */
internal data class ProblemReading(
    val player: ProblemPlayer? = null,
    val positionMs: Long = 0L,
    val bufferedMs: Long = 0L,
    val startup: PlaybackStartupEvidence = PlaybackStartupEvidence.AWAITING,
    val paused: Boolean = false,
    val buffering: Boolean = false,
    val seeking: Boolean = false,
    val seek: Long = 0L,
    val load: Long = 0L,
    val error: Boolean = false,
    val ended: Boolean = false,
    val decoder: ProblemDecoder? = null,
)

/** The entire report schema. No text fields, timestamps, playback objects or native identifiers. */
internal data class ProblemPoint(
    val offsetMs: Int,
    val phase: ProblemPhase,
    val positionMs: Int?,
    val aheadMs: Int?,
    val player: ProblemPlayer?,
    val decoder: ProblemDecoder?,
    val marked: Boolean,
    val recovered: Boolean,
)

/** Main-thread, one physical player lifetime. Only an explicit start can allocate a timeline. */
internal class PlaybackProblem(private val admitted: () -> Boolean) {
    private var retired = false
    private var startedAt: Long? = null
    private var points: MutableList<ProblemPoint>? = null
    private var player: ProblemPlayer? = null
    private var load: Long? = null
    private var seek: Long? = null
    private var previousPosition: Int? = null
    private var progressAt = 0
    private var interrupted = false
    private var lastRegular: ProblemPoint? = null
    private var bucket = -1
    private var bucketCount = 0

    var elapsedMs = 0
        private set
    var markCount = 0
        private set
    var lastMarkMs: Int? = null
        private set
    val recording: Boolean get() = startedAt != null

    private fun current(): Boolean {
        if (!retired && admitted()) return true
        discard()
        return false
    }

    fun start(now: Long, reading: ProblemReading): Boolean {
        if (!current() || points != null || now < 0L) return false
        points = mutableListOf()
        startedAt = now
        sample(now, reading)
        return recording
    }

    fun mark(now: Long, reading: ProblemReading): Boolean = append(now, reading, mark = true)
    fun sample(now: Long, reading: ProblemReading) { append(now, reading) }

    fun stop(now: Long, reading: ProblemReading) {
        append(now, reading, final = true)
        startedAt = null
    }

    fun report(): List<ProblemPoint>? = if (current() && !recording) points?.toList() else null

    fun retire() {
        retired = true
        discard()
    }

    fun discard() {
        startedAt = null
        points = null
        elapsedMs = 0
        markCount = 0
        lastMarkMs = null
        player = null
        load = null
        seek = null
        previousPosition = null
        progressAt = 0
        interrupted = false
        lastRegular = null
        bucket = -1
        bucketCount = 0
    }

    fun belongsTo(currentLoad: Long?) = load == null || load == currentLoad

    private fun append(now: Long, reading: ProblemReading, mark: Boolean = false, final: Boolean = false): Boolean {
        val start = startedAt ?: return false
        if (!current()) return false
        if (!belongsTo(reading.load) || player != null && player != reading.player) {
            discard()
            return false
        }
        if (now < start || now - start < elapsedMs) return false
        if (now - start >= LIMIT_MS) {
            // Never assign a late observation to the end of the allowed window.
            elapsedMs = LIMIT_MS
            startedAt = null
            return false
        }
        if (mark && markCount >= MAX_MARKS) return false
        player = reading.player
        if (reading.load != 0L) load = reading.load
        elapsedMs = (now - start).toInt()
        val seeking = reading.seeking || (seek != null && seek != reading.seek)
        if (load != null) seek = reading.seek
        val starting = reading.player == null || reading.startup == PlaybackStartupEvidence.AWAITING ||
            reading.startup == PlaybackStartupEvidence.UNAVAILABLE
        val position = reading.positionMs.takeIf { !seeking && !starting && it in 0L..604_800_000L }?.toInt()
        val ahead = if (position != null && reading.bufferedMs in 1L..604_800_000L)
            (reading.bufferedMs - position).takeIf { it in 0L..1_800_000L }?.toInt() else null
        val previous = previousPosition
        val advanced = previous != null && position != null && position > previous
        val phase = when {
            reading.error -> ProblemPhase.ERROR
            reading.ended -> ProblemPhase.ENDED
            seeking -> ProblemPhase.SEEKING
            reading.paused -> ProblemPhase.PAUSED
            starting -> ProblemPhase.LOADING
            reading.buffering -> ProblemPhase.BUFFERING
            position != null && previous == position && elapsedMs - progressAt >= 4_000 -> ProblemPhase.STALLED
            else -> ProblemPhase.PLAYING
        }
        val recovered = interrupted && advanced && phase == ProblemPhase.PLAYING
        when (phase) {
            ProblemPhase.BUFFERING, ProblemPhase.STALLED, ProblemPhase.ERROR -> interrupted = true
            ProblemPhase.PLAYING -> if (recovered) interrupted = false
            else -> interrupted = false
        }
        if (phase != ProblemPhase.PLAYING && phase != ProblemPhase.STALLED || position != previous) progressAt = elapsedMs
        previousPosition = if (phase == ProblemPhase.PAUSED || phase == ProblemPhase.SEEKING) null else position

        val point = ProblemPoint(elapsedMs, phase, position, ahead, reading.player, reading.decoder, mark, recovered)
        if (mark) {
            markCount++
            lastMarkMs = elapsedMs
        } else if (!final) {
            // Keep state transitions and a five-second progress trace. Even a chattering engine
            // gets at most two ordinary points per second, with a separate budget for bookmarks.
            val prior = lastRegular
            if (prior != null && !recovered && prior.phase == phase && prior.decoder == reading.decoder &&
                elapsedMs - prior.offsetMs < 5_000) return false
            if (bucket != elapsedMs / 1_000) {
                bucket = elapsedMs / 1_000
                bucketCount = 0
            }
            if (bucketCount >= 2) return false
            bucketCount++
            lastRegular = point
        }
        if (mark || points?.lastOrNull() != point) points?.add(point)
        return true
    }

    companion object {
        const val LIMIT_MS = 30 * 60 * 1_000
        const val MAX_MARKS = 64
    }
}

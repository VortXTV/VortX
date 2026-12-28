package com.vortx.android.player

import com.vortx.android.player.subtitles.SubtitleTimingContract.CUE_TIMELINE_MAX_MS
import com.vortx.android.player.subtitles.SubtitleTimingContract.HAND_MAX_ABS_S
import com.vortx.android.player.subtitles.SubtitleTimingContract.LINE_LIST_MAX_CUES
import com.vortx.android.player.subtitles.TimedCue

/** A local document and a single voice for one presentation. Only a settled player clock can start a line. */
internal class CaptionVoicePlayback private constructor(
    private val cues: List<TimedCue>,
    private val latestEnds: LongArray,
    private val offsetMs: Long,
    private val speak: (String, Float, Float) -> Boolean,
    private val stop: () -> Unit,
) {
    private var last = -1
    private var deadline: Long? = null
    private var lastRate = 0f
    private var lastVolume = 0f
    private var lastSeek = 0L
    private var retired = false

    fun interrupt() {
        if (deadline == null) return
        deadline = null
        stop()
    }

    fun retire() {
        retired = true
        interrupt()
    }

    fun sample(positionMs: Long, rate: Float, volume: Float, nowMs: Long, seek: Long): Boolean {
        if (retired) return false
        if (positionMs !in 0..CUE_TIMELINE_MAX_MS || !(rate > 0f && rate <= 4f && volume > 0f && volume <= 1f)) {
            interrupt()
            return true
        }
        val time = positionMs - offsetMs
        var low = 0
        var high = cues.size
        while (low < high) {
            val mid = (low + high) / 2
            if (latestEnds[mid] < time) low = mid + 1 else high = mid
        }
        // Keep the earliest visible line through nested cues. At an exact handoff, wait one sample.
        val index = low
        if (index == cues.size || time < cues[index].startMs || time >= cues[index].endMs) {
            interrupt()
            last = -1
            return true
        }
        if (index == last) {
            if (seek != lastSeek || rate != lastRate || volume != lastVolume || nowMs >= (deadline ?: Long.MAX_VALUE)) {
                interrupt()
            }
            return true
        }
        interrupt()
        last = index
        val cue = cues[index]
        if (cue.text.length > 512 || cue.text.none { it.isLetterOrDigit() } || music(cue.text)) return true
        if (!speak(cue.text, rate, volume)) {
            retire()
            return false
        }
        lastRate = rate
        lastVolume = volume
        lastSeek = seek
        deadline = nowMs + ((cue.endMs - time) / rate.toDouble()).toLong()
        return true
    }

    companion object {
        private val musical = Regex("""[♩♪♫♬🎵🎶]|\b(?:lyrics?|karaoke|singing|sings|song|music)\b""", RegexOption.IGNORE_CASE)
        fun music(text: String): Boolean = musical.containsMatchIn(text)

        private val remote = Regex("""https?:|(?:^|[^a-z])(?:online|network|cloud|remote)(?:[^a-z]|$)""", RegexOption.IGNORE_CASE)

        // Engine feature keys are checked before requesting a voice. Setting a missing voice can start a download.
        fun installed(name: String, language: String, network: Boolean, features: Set<String>?): Boolean =
            !network && name.isNotBlank() && !remote.containsMatchIn(name) &&
                language.isNotBlank() && language != "und" && features != null &&
                "notInstalled" !in features && "networkTts" !in features

        fun create(
            cues: List<TimedCue>, offsetMs: Long, speak: (String, Float, Float) -> Boolean, stop: () -> Unit,
        ): CaptionVoicePlayback? {
            val limit = HAND_MAX_ABS_S * 1_000
            if (cues.size !in 1..LINE_LIST_MAX_CUES || offsetMs !in -limit..limit) return null
            val ends = LongArray(cues.size)
            var previous = 0L
            var latest = 0L
            for ((index, cue) in cues.withIndex()) {
                if (cue.startMs < previous || cue.endMs <= cue.startMs || cue.endMs > CUE_TIMELINE_MAX_MS) return null
                previous = cue.startMs
                latest = maxOf(latest, cue.endMs)
                ends[index] = latest
            }
            return CaptionVoicePlayback(cues, ends, offsetMs, speak, stop)
        }
    }
}

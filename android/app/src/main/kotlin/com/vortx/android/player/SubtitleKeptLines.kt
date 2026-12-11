package com.vortx.android.player

import androidx.media3.common.util.UnstableApi
import com.vortx.android.player.subtitles.Media3AddonSubtitleParser
import com.vortx.android.player.subtitles.SubtitlePoolClient
import com.vortx.android.player.subtitles.TimedCue
import java.io.File

/**
 * The lines the hand tools read (design S2, S3): a community file's local copy, or a prepared timing file. Read
 * in app memory only, never sent anywhere. Called off the main thread only.
 */
@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
@OptIn(UnstableApi::class)
internal object SubtitleKeptLines {
    /** The lines of the local copy at [path], or null when its kind is unknown or its size is out of bounds. */
    fun readLocal(
        path: String,
        maxBytes: Int = SubtitlePoolClient.SUBTITLE_BODY_MAX_BYTES,
        parse: (ByteArray, Media3AddonSubtitleParser.Format) -> List<TimedCue>? = ::parse,
    ): List<TimedCue>? {
        val file = File(path)
        if (!file.isAbsolute) return null
        val format = when (file.extension.lowercase()) {
            "srt" -> Media3AddonSubtitleParser.Format.SRT
            "vtt" -> Media3AddonSubtitleParser.Format.VTT
            "ass", "ssa" -> Media3AddonSubtitleParser.Format.ASS
            else -> return null
        }
        if (!file.isFile || file.length() !in 1L..maxBytes.toLong()) return null
        val bytes = runCatching { file.readBytes() }.getOrNull()?.takeIf { it.size in 1..maxBytes } ?: return null
        return parse(bytes, format)
    }

    /** The lines of a prepared timing file (SRT). */
    fun parseSrt(srt: ByteArray): List<TimedCue>? = parse(srt, Media3AddonSubtitleParser.Format.SRT)

    private fun parse(bytes: ByteArray, format: Media3AddonSubtitleParser.Format): List<TimedCue>? =
        Media3AddonSubtitleParser.parse(bytes, format, permitsUse = { true }, isCancelled = { false })?.cues
}

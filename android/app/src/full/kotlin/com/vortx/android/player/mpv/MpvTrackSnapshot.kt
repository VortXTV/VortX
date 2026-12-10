package com.vortx.android.player.mpv

import com.vortx.android.player.PlayerTrack
import org.json.JSONArray

internal data class MpvTrackSnapshot(val audio: List<PlayerTrack>, val subtitles: List<PlayerTrack>)

/** Null means unavailable/malformed, not an authoritative empty track list. Parse atomically. */
internal fun parseMpvTrackSnapshot(json: String?): MpvTrackSnapshot? {
    if (json == null) return null
    return runCatching {
        val array = JSONArray(json)
        val audio = mutableListOf<PlayerTrack>()
        val subtitles = mutableListOf<PlayerTrack>()
        for (index in 0 until array.length()) {
            val track = array.getJSONObject(index)
            val type = track.optString("type")
            val id = track.optInt("id", -1)
            if (id < 0) continue
            val entry = PlayerTrack(
                id = id,
                title = track.optString("title").ifEmpty {
                    track.optString("lang").ifEmpty { "$type $id" }
                },
                lang = track.optString("lang").ifEmpty { null },
                selected = track.optBoolean("selected", false),
                forced = track.optBoolean("forced", false),
                channels = if (type == "audio") track.optInt("demux-channel-count", 0) else 0,
            )
            when (type) {
                "audio" -> audio.add(entry)
                "sub" -> subtitles.add(entry)
            }
        }
        MpvTrackSnapshot(audio, subtitles)
    }.getOrNull()
}

/**
 * libmpv keeps a hidden primary subtitle selected (`sub-visibility=no`) so turning it back on never reselects a
 * demuxer stream. The chrome reads `selected` as "showing", so the hidden primary is presented as Off; a
 * secondary subtitle keeps its own mark. Apple `MPVTrack.presentingPrimarySubtitle`.
 */
internal fun MpvTrackSnapshot.presentingPrimarySubtitle(primarySid: Int?, visible: Boolean): MpvTrackSnapshot {
    if (visible || primarySid == null || primarySid < 0) return this
    return copy(subtitles = subtitles.map { if (it.id == primarySid && it.selected) it.copy(selected = false) else it })
}

/**
 * The property writes for one primary subtitle choice. Writing `sid` mid-play makes mpv run a demuxer refresh-seek
 * that throws away and re-reads the forward cache, so Off and turning the held track back on flip only
 * `sub-visibility`; `sid` is written only when a DIFFERENT track is chosen. A null [track] keeps the current one.
 */
internal fun mpvPrimarySubtitleWrites(currentSid: Int?, track: Int?, visible: Boolean): List<Pair<String, String>> {
    val id = track?.takeIf { it >= 0 }
    val sid = if (id != null && id != currentSid) listOf("sid" to id.toString()) else emptyList()
    return sid + ("sub-visibility" to if (visible && id != null) "yes" else "no")
}

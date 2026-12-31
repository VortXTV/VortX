package com.vortx.android.player.mpv

import com.vortx.android.player.DolbyVisionInput
import com.vortx.android.player.declaredDolbyVision
import com.vortx.android.player.PlayerTrack
import com.vortx.android.player.SubtitleInspection
import com.vortx.android.player.TrackDisposition
import org.json.JSONArray
import org.json.JSONObject
import com.vortx.android.player.presenting

internal data class MpvTrackSnapshot(
    val audio: List<PlayerTrack>, val subtitles: List<PlayerTrack>, val dolbyVision: DolbyVisionInput? = null,
    val selectedH264: Boolean = false,
)

private fun positiveTrackNumber(value: Any?): Int? = when (value) {
    is Int -> value.takeIf { it > 0 }
    is Long -> value.takeIf { it in 1L..Int.MAX_VALUE.toLong() }?.toInt()
    else -> null
}

private fun JSONArray.selectedVideo(vid: Int): JSONObject? {
    if (vid <= 0 || length() > 4096) return null
    var found: JSONObject? = null
    for (index in 0 until length()) {
        val row = optJSONObject(index) ?: return null
        if (row.opt("type") != "video") continue
        val id = positiveTrackNumber(row.opt("id")) ?: return null
        if (id != vid && row.opt("selected") == false) continue
        if (found != null || id != vid || row.opt("selected") != true ||
            row.has("image") && row.opt("image") != false ||
            row.has("albumart") && row.opt("albumart") != false) return null
        found = row
    }
    return found
}

/** Null means unavailable/malformed, not an authoritative empty track list. Parse atomically. */
internal fun parseMpvTrackSnapshot(json: String?, selectedVideoId: Int? = null): MpvTrackSnapshot? {
    if (json == null) return null
    return runCatching {
        val array = JSONArray(json)
        val audio = mutableListOf<PlayerTrack>()
        val subtitles = mutableListOf<PlayerTrack>()
        val seen = mutableSetOf<Pair<String, Int>>()
        val duplicates = mutableSetOf<Pair<String, Int>>()
        for (index in 0 until array.length()) {
            val track = array.getJSONObject(index)
            val type = track.optString("type")
            if (type != "audio" && type != "sub") continue
            val id = positiveTrackNumber(track.opt("id")) ?: continue
            if (!seen.add(type to id)) {
                duplicates.add(type to id)
                continue
            }
            val language = (track.opt("lang") as? String)?.takeIf(String::isNotEmpty)
            val entry = PlayerTrack(
                id = id,
                title = track.optString("title").ifEmpty {
                    language ?: "$type $id"
                },
                lang = language,
                selected = if (type == "audio") track.opt("selected") == true else track.optBoolean("selected", false),
                inspection = if (type == "sub") SubtitleInspection.of(
                    track.opt("codec") as? String, external = track.opt("external") as? Boolean,
                ) else null,
                // All internal tracks are candidates. Playback evidence separately requires selection.
                fileAudio = type == "audio" && track.opt("external") == false &&
                    (track.isNull("lang") || track.opt("lang") is String) && track.opt("id") == id,
                forced = track.optBoolean("forced", false),
                channels = if (type == "audio") track.optInt("demux-channel-count", 0) else 0,
                disposition = TrackDisposition(
                    described = type == "audio" && track.opt("visual-impaired") == true,
                    hearingImpaired = type == "audio" && track.opt("hearing-impaired") == true,
                    sdh = type == "sub" && track.opt("hearing-impaired") == true,
                    commentary = track.opt("commentary") == true,
                    containerDefault = track.opt("default") == true,
                    original = if (type == "audio" && track.opt("original") == true) true else null,
                ),
            )
            when (type) {
                "audio" -> audio.add(entry)
                "sub" -> subtitles.add(entry)
            }
        }
        if (duplicates.isNotEmpty()) {
            audio.removeAll { ("audio" to it.id) in duplicates }
            subtitles.removeAll { ("sub" to it.id) in duplicates }
        }
        val video = if (selectedVideoId != null && json.length <= 1024 * 1024) array.selectedVideo(selectedVideoId) else null
        // Profile and level describe the input. Neither proves an enhancement layer or display mapping.
        val profile = positiveTrackNumber(video?.opt("dolby-vision-profile"))
        val level = positiveTrackNumber(video?.opt("dolby-vision-level"))
        MpvTrackSnapshot(audio, subtitles,
            if (profile != null && level != null) declaredDolbyVision(profile, level) else null,
            selectedH264 = video?.opt("codec") == "h264" && !video.has("dolby-vision-profile"))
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

/** The subtitle list without the app's timing variants: one row per mounted subtitle (design 5.7). */
internal fun MpvTrackSnapshot.hidingMountedVariants(ledger: com.vortx.android.player.subtitles.SubtitleMountLedger): MpvTrackSnapshot =
    copy(subtitles = ledger.presenting(subtitles))

/**
 * The language and forced flag of the reference track [referenceSid], read from mpv's track list. A value
 * mpv does not state as a plain string or boolean stays unknown (null), so rules that need it fail closed.
 */
internal fun mpvReferenceTrackFacts(rawTrackList: String?, referenceSid: Long): Pair<String?, Boolean?> {
    if (rawTrackList == null || rawTrackList.length > 1024 * 1024) return null to null
    return try {
        val tracks = org.json.JSONArray(rawTrackList)
        for (index in 0 until minOf(tracks.length(), 4096)) {
            val row = tracks.optJSONObject(index) ?: continue
            val id = (row.opt("id") as? Number)?.toLong() ?: continue
            if (id != referenceSid || row.opt("type") != "sub") continue
            val language = (row.opt("lang") as? String)?.trim()?.takeIf { it.isNotEmpty() }
            return language to (row.opt("forced") as? Boolean)
        }
        null to null
    } catch (_: org.json.JSONException) {
        null to null
    }
}

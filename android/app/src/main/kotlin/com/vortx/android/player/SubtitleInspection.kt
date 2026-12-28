package com.vortx.android.player

import java.util.Locale

/** Display evidence from the already published inventory. Never interpret a track title or expose raw codec fields. */
@ConsistentCopyVisibility
data class SubtitleInspection private constructor(
    val codec: String?, val bitmap: Boolean?, val embedded: Boolean?, val protected: Boolean,
) {
    companion object {
        internal fun of(raw: String?, external: Boolean?, protected: Boolean = false, wrappedMime: String? = null): SubtitleInspection {
            // Media3's subtitle transcoder stores the input MIME in Format.codecs for decoded cue samples.
            val declared = if (raw == "application/x-media3-cues") wrappedMime?.takeIf { '/' in it } else raw
            val codec = when (declared?.takeIf { it.length <= 64 }?.lowercase(Locale.ROOT)) {
                "application/pgs", "hdmv_pgs_subtitle", "pgssub", "pgs" -> "PGS"
                "application/vobsub", "dvd_subtitle", "dvdsub", "vobsub" -> "VobSub"
                "application/dvbsubs", "dvb_subtitle", "dvbsub" -> "DVB"
                "application/x-subrip", "subrip", "srt" -> "SRT"
                "application/x-mp4-vtt", "text/vtt", "webvtt" -> "WebVTT"
                "text/x-ssa", "ssa" -> "SSA"
                "text/x-ass", "ass" -> "ASS"
                "application/ttml+xml", "ttml" -> "TTML"
                "application/x-quicktime-tx3g", "mov_text" -> "tx3g"
                "application/cea-608", "application/x-mp4-cea-608", "eia_608" -> "CEA-608"
                "application/cea-708" -> "CEA-708"
                else -> null
            }
            val bitmap = when (codec) {
                "PGS", "VobSub", "DVB" -> true
                null -> null
                else -> false
            }
            return SubtitleInspection(codec, bitmap, external?.not(), protected)
        }
    }
}

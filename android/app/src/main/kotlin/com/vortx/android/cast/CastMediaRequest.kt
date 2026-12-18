package com.vortx.android.cast

import com.google.android.gms.cast.MediaInfo
import com.google.android.gms.cast.MediaLoadRequestData
import com.google.android.gms.cast.MediaMetadata
import com.google.android.gms.cast.MediaTrack
import com.vortx.android.model.Playable
import org.json.JSONObject

/// Assembles the Cast SDK `MediaLoadRequestData` that tells a receiver what to play: the stream URL, its
/// content type, the title metadata, an approved WebVTT track, and the start position. This is the
/// Android analogue of the Apple external-handoff `HandoffIdentity` -- the payload that reproduces the
/// current playback on another device. The pure MIME / gating decisions live in [CastEligibility]; this
/// file only marshals them into Cast SDK objects.
object CastMediaRequest {

    internal const val LOAD_ID_KEY = "vortxLoad"
    internal const val SUBTITLE_TRACK_ID = 1L

    /// Build the receiver load request for [playable], resuming at [startPositionMs] (clamped to >= 0).
    internal fun build(playable: Playable, startPositionMs: Long, loadId: String,
              approvedCaptionKey: String?, autoplay: Boolean, destination: CastMediaProbe.Destination): MediaLoadRequestData {
        val episode = CastEligibility.episode(playable)
        val type = if (episode != null) MediaMetadata.MEDIA_TYPE_TV_SHOW else MediaMetadata.MEDIA_TYPE_MOVIE
        val metadata = MediaMetadata(type).apply {
            putString(MediaMetadata.KEY_TITLE, CastEligibility.catalogueTitle(playable) ?: "VortX")
            episode?.season?.let { putInt(MediaMetadata.KEY_SEASON_NUMBER, it) }
            episode?.number?.let { putInt(MediaMetadata.KEY_EPISODE_NUMBER, it) }
        }

        val caption = approvedCaptionKey?.let { key ->
            val url = requireNotNull(CastEligibility.permittedCaption(playable, key))
            MediaTrack.Builder(SUBTITLE_TRACK_ID, MediaTrack.TYPE_TEXT)
                .setSubtype(MediaTrack.SUBTYPE_SUBTITLES)
                .setContentId(url)
                .setContentType("text/vtt")
                .setName("Selected captions")
                .build()
        }

        val mediaInfo = MediaInfo.Builder(destination.url)
            .setStreamType(if (playable.isLive) MediaInfo.STREAM_TYPE_LIVE else MediaInfo.STREAM_TYPE_BUFFERED)
            .setContentType(destination.contentType)
            .setMetadata(metadata)
            .setCustomData(JSONObject().put(LOAD_ID_KEY, loadId))
            .apply { if (caption != null) setMediaTracks(listOf(caption)) }
            .build()

        return MediaLoadRequestData.Builder()
            .setMediaInfo(mediaInfo)
            .apply { if (caption != null) setActiveTrackIds(longArrayOf(SUBTITLE_TRACK_ID)) }
            .setAutoplay(autoplay)
            .apply { if (!playable.isLive) setCurrentTime(startPositionMs.coerceAtLeast(0L)) }
            .build()
    }
}

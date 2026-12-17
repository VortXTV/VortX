package com.vortx.android.cast

import com.google.android.gms.cast.MediaStatus
import com.google.android.gms.cast.MediaTrack
import com.vortx.android.player.subtitles.SubtitleTimingMemory
import java.security.MessageDigest
import java.util.Locale

/** Receiver fields are untrusted. Display only short labels, never a content ID or arbitrary metadata. */
internal fun receiverLabel(value: String?): String? = value?.takeIf { it.length in 1..64 }?.trim()
    ?.takeIf { it.isNotEmpty() && it.all { c -> c.isLetterOrDigit() || c in " ()[]-_,.+" } }

private fun MediaTrack.track(): ReceiverTrack {
    val kind = when {
        type == MediaTrack.TYPE_AUDIO -> ReceiverTrackKind.AUDIO
        type != MediaTrack.TYPE_TEXT -> ReceiverTrackKind.OTHER
        subtype == MediaTrack.SUBTYPE_METADATA || subtype == MediaTrack.SUBTYPE_CHAPTERS -> ReceiverTrackKind.OTHER
        roles?.contains(MediaTrack.ROLE_FORCED_SUBTITLE) == true -> ReceiverTrackKind.FIXED_TEXT
        subtype == MediaTrack.SUBTYPE_CAPTIONS || subtype == MediaTrack.SUBTYPE_SUBTITLES -> ReceiverTrackKind.CAPTION
        else -> ReceiverTrackKind.FIXED_TEXT
    }
    val languageLabel = receiverLabel(language)?.let { Locale.forLanguageTag(it).displayName.takeIf(String::isNotBlank) }
    // A reused numeric ID with different content or metadata invalidates the old row. Retain no URL.
    val digest = MessageDigest.getInstance("SHA-256")
    for (field in listOf(type.toString(), subtype.toString(), contentId, contentType, language, name, roles?.toString())) {
        digest.update("${field?.length}:".toByteArray())
        if (field != null) digest.update(field.toByteArray())
    }
    return ReceiverTrack(id, kind, receiverLabel(name) ?: languageLabel, String(digest.digest(), Charsets.ISO_8859_1))
}

/** A receiver can reuse custom data while switching to an ad or a different queue item. */
internal fun receiverOwnsContent(expected: String?, contentId: String?, contentUrl: String?, ad: Boolean) =
    !ad && !expected.isNullOrBlank() && contentId == expected && (contentUrl.isNullOrBlank() || contentUrl == expected)

internal fun MediaStatus.activeCaptionKey(): String? {
    val tracks = mediaInfo?.mediaTracks?.takeIf { it.size in 1..ReceiverInventory.LIMIT } ?: return null
    val active = activeTrackIds?.takeIf { it.size in 1..tracks.size } ?: return null
    if (active.distinct().size != active.size || active.any { id -> tracks.count { it.id == id } != 1 }) return null
    val text = tracks.singleOrNull { it.type == MediaTrack.TYPE_TEXT && it.id in active } ?: return null
    if (text.id != CastMediaRequest.SUBTITLE_TRACK_ID || text.subtype != MediaTrack.SUBTYPE_SUBTITLES ||
        !text.contentType.equals("text/vtt", ignoreCase = true)) return null
    val address = text.contentId?.takeIf { it.length in 1..512 && it == it.trim() } ?: return null
    return SubtitleTimingMemory.addonSubtitleKey(address)
}

internal fun MediaStatus.receiverFrame(
    binding: CastSessionCoordinator.Binding, owner: String, load: String, sessionId: String, expectedContent: String,
): ReceiverFrame? {
    val info = mediaInfo ?: return null
    if (sessionId.isBlank() || info.customData?.opt(CastMediaRequest.LOAD_ID_KEY) != load ||
        info.contentId != expectedContent || !info.contentUrl.isNullOrBlank() && info.contentUrl != expectedContent ||
        isPlayingAd || playerState != MediaStatus.PLAYER_STATE_PLAYING &&
        playerState != MediaStatus.PLAYER_STATE_PAUSED && playerState != MediaStatus.PLAYER_STATE_BUFFERING) return null
    // CAF 23 exposes the media session ID in the public status JSON, distinct from the Cast session ID.
    val mediaSession = toJson().optLong("mediaSessionId", -1L)
    if (mediaSession <= 0L) return null
    val inventory = info.mediaTracks?.takeIf { it.size in 1..ReceiverInventory.LIMIT }?.let { tracks ->
        ReceiverInventory.read(tracks.map { it.track() }, activeTrackIds,
            isMediaCommandSupported(MediaStatus.COMMAND_EDIT_TRACKS))
    }
    return ReceiverFrame(binding, ReceiverMedia(owner, load, sessionId, mediaSession, currentItemId), inventory)
}

package com.vortx.android.skip

import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable

/** Capture the exact selection before asynchronous resolution, independently of the tracking id. */
internal fun MetaDetail.skipIdentity(
    expectedId: String, expectedType: MediaType, targetId: String?, row: Episode?,
): MountedSkipIdentity? {
    if (id != expectedId || type != expectedType || hasEpisodeChoices) return null
    if (type == MediaType.SERIES) {
        if (row == null || row.id != targetId || !row.hasExplicitEpisode ||
            videos.singleOrNull { it.id == targetId } != row) return null
    } else if (row != null || targetId != null && targetId != id) return null
    return MountedSkipIdentity.create(type.id, id, row?.id ?: id, row?.season?.takeIf { row.hasExplicitSeason },
        row?.episode, saved = false)
}

internal fun Playable.mountedSkipIdentity(): MountedSkipIdentity? {
    if (privateSession != null || isLive || isTrailer) return null
    val context = playbackContext
    val selected = skipIdentity
    if (selected == null) {
        // A native stream with an invalid selection must not be rescued by a stale saved identity.
        if (context == null || context.nativeSessionRevision != null || watchPartyVideoId != null ||
            (mediaRef != null && mediaRef != context.toMediaRef())) return null
        return MountedSkipIdentity.create(context.type, context.contentId, context.videoId, context.season,
            context.episode, saved = true)
    }
    if (watchPartyVideoId != selected.videoId || downloadedPlaybackAdmission != null) return null
    if (context != null) {
        if (context.videoId != selected.videoId || context.episode != null && context.episode != selected.episode ||
            context.season != null && context.season != selected.season &&
            !(context.season == 0 && selected.season == null && selected.episode != null)) return null
        if (MountedSkipIdentity.create(context.type, context.contentId, context.videoId, selected.season,
                selected.episode, saved = false) != selected) return null
    }
    return selected
}

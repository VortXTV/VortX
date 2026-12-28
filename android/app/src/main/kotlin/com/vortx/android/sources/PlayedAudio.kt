package com.vortx.android.sources

import com.vortx.android.VortXApplication
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.profile.LastStreamStore
import com.vortx.android.profile.ProfileStore
import java.util.Locale

// The store hashes this framed identity before saving anything. Never store an account, slot or profile name.
internal fun trackViewerScope(owner: String, profile: String, slot: String): String =
    "profile-v1|" + owner.length + ":" + owner + profile.length + ":" + profile + slot

/** One selected adult viewer. A fresh picker confirmation cannot renew an open player. */
internal data class TrackViewer(
    val epoch: PlaybackOwnerToken, val access: Any, val profileId: String, val scope: String, val account: String,
) {
    override fun toString() = "TrackViewer"

    fun retainedBy(now: TrackViewer?): Boolean =
        epoch.isActive && now != null && now.epoch === epoch && now.access === access &&
            now.profileId == profileId && now.scope == scope && now.account == account

    companion object {
        fun current(app: VortXApplication?): TrackViewer? {
            val epoch = PlaybackOwnerEpoch.capture() ?: return null
            val manager = app?.syncManager ?: return null
            val store = ProfileStore.sharedOrNull() ?: return null
            val access = store.preparedPlaybackAccess ?: return null
            val roster = store.pickerRoster.value ?: return null
            val profile = store.active ?: return null
            if (profile.isKids || profile.id.isBlank() || roster.activeID != profile.id ||
                roster.profiles !== store.profiles || roster.needsSelection || store.needsPicker ||
                roster.profiles.singleOrNull { it.id == profile.id } !== profile ||
                manager.sessionOwnerPresentation.value != roster.account ||
                LastStreamStore.confirmedOwner() != roster.account.id || roster.account.id.isBlank()) return null
            val scope = trackViewerScope(roster.account.id, profile.id, store.activeKeychainAccount)
            if (!PlaybackOwnerEpoch.isCurrent(epoch) || store.preparedPlaybackAccess !== access ||
                store.pickerRoster.value !== roster || app.syncManager !== manager) return null
            return TrackViewer(epoch, access, profile.id, scope, roster.account.id)
        }
    }
}

private val torrentDigest = Regex("[0-9a-fA-F]{40}")

/** Coerced or omitted indices, hybrids and direct links cannot borrow a file observation. */
internal fun StreamSource.playedAudioKey(): VerifiedTrackFacts.FileKey? {
    val hash = infoHash ?: return null
    val index = indexedTorrentEvidence ?: return null
    if (!isTorrent || isMediaServer || isUsenet || url != null || ytId != null || externalUrl != null ||
        nzbUrl != null || nzbUrls.isNotEmpty() || usenetServers.isNotEmpty() || usenetKnownHash != null || vortxProvider != null ||
        communityJsTransport || fileMustInclude != null || index != fileIdx || index !in 0..999_999 ||
        !torrentDigest.matches(hash) || hash.all { it == '0' }) return null
    return VerifiedTrackFacts.FileKey.torrent(hash, index)
}

private val spokenLanguages = Locale.getISOLanguages().toSet()

internal fun VerifiedTrackFactsStore.Snapshot.playedAudioLabel(source: StreamSource): String? {
    val key = source.playedAudioKey() ?: return null
    val heard = facts(key)?.audio?.mapNotNull { audio ->
        val language = audio.language?.takeIf { it in spokenLanguages } ?: return@mapNotNull null
        val name = Locale.forLanguageTag(language).getDisplayLanguage(Locale.ENGLISH)
        name + audio.channels?.let { " ($it ch)" }.orEmpty()
    }?.distinct().orEmpty()
    return if (heard.isEmpty()) null else "Played audio · " + heard.joinToString(", ", limit = 2, truncated = "…")
}

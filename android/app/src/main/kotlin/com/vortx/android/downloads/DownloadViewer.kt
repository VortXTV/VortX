package com.vortx.android.downloads

import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.PlaybackContext
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.ProfileStore

/** The stable server owner and the narrower local account generation have different lifetimes.
 * A device-wide or restored setting alone never grants permission to remove a file. */
@ConsistentCopyVisibility
internal data class DownloadViewer private constructor(
    val owner: String, val stamp: String, private val playback: PlaybackContext.Owner,
    private val accountPrefix: String,
) {
    val preferencePrefix get() = "$accountPrefix$owner.$stamp."
    val consentKey get() = preferencePrefix + "delete"

    fun consented(shared: Boolean, local: String?) = shared && local == stamp

    fun canReclaim(row: DownloadRecord, request: PlaybackContext.Owner, transferCurrent: Boolean): Boolean {
        if (!transferCurrent || row.state != DownloadState.COMPLETED || playback != request ||
            !ServerDownloads.visible(row, owner)) return false
        // Old, unbound device copies remain playable. Automatic removal needs a positive owner match.
        return if (row.serverOriginal != null) row.tripViewer == null else row.tripViewer == stamp
    }

    companion object {
        fun accountPrefix(account: String) = "offline.review." + ServerDownloads.digest("trip", account) + "."


        fun create(account: String, generation: Long, profile: String, slot: String, engineHistory: Boolean): DownloadViewer {
            val owner = ServerDownloads.owner(account, profile)
            val stamp = ServerDownloads.digest("offline-viewer", owner, generation.toString(), slot, engineHistory.toString())
            return DownloadViewer(owner, stamp, PlaybackContext.Owner(profile, engineHistory), accountPrefix(account))
        }

        fun current(): DownloadViewer? {
            val epoch = PlaybackOwnerEpoch.capture() ?: return null
            val store = ProfileStore.sharedOrNull() ?: return null
            val selection = store.preparedPlaybackAccess ?: return null
            val roster = store.pickerRoster.value ?: return null
            val profile = store.active ?: return null
            if (profile.isKids || profile.id.isBlank() || roster.activeID != profile.id || roster.account.id.isBlank() ||
                roster.needsSelection || store.needsPicker || roster.profiles.singleOrNull { it.id == profile.id } != profile)
                return null
            return create(roster.account.id, roster.account.generation, profile.id,
                store.keychainAccount(profile), store.activeUsesEngineHistory).takeIf {
                PlaybackOwnerEpoch.isCurrent(epoch) && store.preparedPlaybackAccess === selection &&
                    store.pickerRoster.value === roster && store.active == profile && !store.needsPicker
            }
        }
    }
}

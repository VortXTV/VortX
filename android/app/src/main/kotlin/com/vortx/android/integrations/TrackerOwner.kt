package com.vortx.android.integrations

import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sync.SessionOwnerSnapshot

/** Local profile evidence is additional to the account, mount and credential gates. */
internal class TrackerOwner private constructor(val id: String, val current: () -> Boolean) {
    companion object {
        fun capture(account: SessionOwnerSnapshot.Account): TrackerOwner? {
            val token = PlaybackOwnerEpoch.capture() ?: return null
            val store = ProfileStore.sharedOrNull() ?: return null
            val roster = store.pickerRoster.value ?: return null
            val access = store.preparedPlaybackAccess ?: return null
            val proof = TraktPersonal.viewerProof(roster, store.profiles, store.active, store.needsPicker) ?: return null
            return TrackerOwner(roster.activeID) {
                PlaybackOwnerEpoch.isCurrent(token) && store.preparedPlaybackAccess === access &&
                    roster.account == account && store.isUnrestrictedAdult(roster) &&
                    TraktPersonal.viewerProof(roster, store.profiles, store.active, store.needsPicker) === proof
            }.takeIf { it.current() }
        }
    }
}

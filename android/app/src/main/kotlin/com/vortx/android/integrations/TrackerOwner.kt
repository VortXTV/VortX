package com.vortx.android.integrations

import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.SessionOwnerSnapshot

/** A republished roster must prove the same mounted owner with its own current rights. */
internal fun AdmittedPickerRoster.retainsTrackerOwner(
    live: AdmittedPickerRoster, profiles: List<UserProfile>, active: UserProfile?, needsPicker: Boolean,
): Boolean = mount === live.mount && account == live.account && activeID == live.activeID &&
    TraktPersonal.viewerProof(live, profiles, active, needsPicker) != null

/** Local profile evidence is additional to the account, mount and credential gates. */
internal class TrackerOwner private constructor(val id: String, val current: () -> Boolean) {
    companion object {
        fun capture(account: SessionOwnerSnapshot.Account): TrackerOwner? {
            val token = PlaybackOwnerEpoch.capture() ?: return null
            val store = ProfileStore.sharedOrNull() ?: return null
            val roster = store.pickerRoster.value ?: return null
            val access = store.preparedPlaybackAccess ?: return null
            if (roster.account != account || !store.isUnrestrictedAdult(roster)) return null
            TraktPersonal.viewerProof(roster, store.profiles, store.active, store.needsPicker) ?: return null
            return TrackerOwner(roster.activeID) {
                val live = store.pickerRoster.value
                live != null && roster.retainsTrackerOwner(live, store.profiles, store.active, store.needsPicker) &&
                    store.isUnrestrictedAdult(live) && store.preparedPlaybackAccess === access && PlaybackOwnerEpoch.isCurrent(token)
            }.takeIf { it.current() }
        }
    }
}

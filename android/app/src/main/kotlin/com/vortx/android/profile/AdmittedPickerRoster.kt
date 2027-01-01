package com.vortx.android.profile

import com.vortx.android.sync.SessionOwnerSnapshot

/** The installed host roster belongs to this exact authenticated native mount. */
internal class AdmittedPickerRoster @JvmOverloads constructor(
    val mount: Any,
    val account: SessionOwnerSnapshot.Account,
    val profiles: List<UserProfile>,
    val activeID: String,
    val selectionPending: Boolean,
    val launchConfirmed: Boolean,
    // Continuing a displayed profile is not a PIN confirmation.
    val viewerContinues: Boolean = false,
) {
    val needsSelection: Boolean get() = selectionPending || (profiles.size > 1 && !launchConfirmed && !viewerContinues)

    // Each roster publication retires earlier comparisons, including a same-profile policy change.
    // Only this opaque marker may outlive a publication in a detail screen.
    private val comparisonIdentity = Any()

    fun comparisonAccess(liveProfiles: List<UserProfile>, active: UserProfile?, needsPicker: Boolean,
                         sourceProfileId: String): Any? = comparisonIdentity.takeIf {
        !needsSelection && !needsPicker && profiles === liveProfiles &&
            activeID == sourceProfileId && active?.id == activeID
    }
}

/** A local episode book survives presentation-only roster publications. Keep
 *  the mount, account and selected viewer, never the profile or PIN itself. */
internal class EpisodeBookViewer(roster: AdmittedPickerRoster, private val access: Any) {
    private val mount = roster.mount
    private val account = roster.account
    private val profile = roster.activeID

    fun current(live: AdmittedPickerRoster?, selection: Any?): Boolean =
        selection === access && live != null && live.mount === mount && live.account == account &&
            live.activeID == profile && !live.needsSelection
}

/** Launch-local only. A persisted active profile is not a completed chooser handoff. */
internal data class PickerLaunchSelection(val account: SessionOwnerSnapshot.Account, val profileID: String) {
    fun matches(current: SessionOwnerSnapshot.Account, activeID: String): Boolean =
        account == current && profileID == activeID
}

internal enum class ProfilePickerEntry { CONTENT, CHOOSE, UNAVAILABLE }

internal fun profilePickerEntry(
    nativeHost: Boolean,
    signedOut: Boolean,
    roster: AdmittedPickerRoster?,
): ProfilePickerEntry = when {
    !nativeHost || signedOut -> ProfilePickerEntry.CONTENT
    roster == null -> ProfilePickerEntry.UNAVAILABLE
    roster.needsSelection -> ProfilePickerEntry.CHOOSE
    else -> ProfilePickerEntry.CONTENT
}

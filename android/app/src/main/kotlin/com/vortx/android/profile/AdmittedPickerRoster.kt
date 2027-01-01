package com.vortx.android.profile

import com.vortx.android.engine.NativePickerAccess
import com.vortx.android.engine.VortxNativeSession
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

    // The native viewer revision also covers locks and maturity limits that UserProfile
    // does not expose. Compare the already admitted profile in place, never copy its PIN.
    private val viewer = (mount as? VortxNativeSession)?.sourceSelection()

    fun sameViewer(nextMount: Any?, nextAccount: SessionOwnerSnapshot.Account?,
                   nextProfiles: List<UserProfile>, nextID: String?): Boolean {
        if (mount !== nextMount || account != nextAccount || activeID != nextID ||
            mount is VortxNativeSession && viewer?.sameViewer(mount.sourceSelection()) != true) return false
        val before = profiles.singleOrNull { it.id == activeID } ?: return false
        val after = nextProfiles.singleOrNull { it.id == activeID } ?: return false
        return !preparedProfileChanged(before, after, false, false) &&
            before.isOwner == after.isOwner && before.usesEngineHistory == after.usesEngineHistory
    }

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
internal data class PickerLaunchSelection(
    val account: SessionOwnerSnapshot.Account, val profileID: String, private val access: NativePickerAccess? = null,
) {
    fun matches(current: SessionOwnerSnapshot.Account, activeID: String): Boolean =
        account == current && profileID == activeID

    fun renewed(
        current: SessionOwnerSnapshot.Account, activeID: String, next: NativePickerAccess?,
        previous: AdmittedPickerRoster?, sameViewer: Boolean, ownPinEdit: Boolean, pending: Boolean,
    ): PickerLaunchSelection? {
        if (pending || !matches(current, activeID)) return null
        if (!sameViewer) {
            if (previous == null) {
                if (access?.unchanged(next) != true) return null
            } else if (!ownPinEdit || !previous.launchConfirmed || access?.onlyPinChanged(next) != true) return null
        }
        return PickerLaunchSelection(current, activeID, next)
    }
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

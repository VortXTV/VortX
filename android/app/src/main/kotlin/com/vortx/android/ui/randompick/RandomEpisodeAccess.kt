package com.vortx.android.ui.randompick

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.engine.NativeSourceSelection
import com.vortx.android.profile.UserProfile

/** Actual immutable adapter witness: a fallback profile ID is never an admitted selection. */
internal class RandomEpisodeAccess private constructor(
    val owner: ContinueWatchingOwner,
    private val profile: UserProfile,
    val effectiveMetaId: String,
    private val selection: Any,
    private val sources: NativeSourceSelection,
) {
    // A display-only change republishes the DTO. A new selection, even back to
    // the same profile, or a change to the source request must retire the pick.
    override fun equals(other: Any?): Boolean = other is RandomEpisodeAccess &&
        owner == other.owner && effectiveMetaId == other.effectiveMetaId &&
        selection === other.selection && sources.sameSource(other.sources) &&
        profile.pin == other.profile.pin && profile.isOwner == other.profile.isOwner &&
        profile.usesOwnAccount == other.profile.usesOwnAccount

    override fun hashCode() = 31 * owner.hashCode() + effectiveMetaId.hashCode()

    companion object {
        fun capture(
            owner: ContinueWatchingOwner,
            profile: UserProfile?,
            needsPicker: Boolean,
            effectiveMetaId: String,
            sourceProfileId: String,
            routeAdmitted: Boolean,
            selection: Any,
            sources: NativeSourceSelection,
        ): RandomEpisodeAccess? {
            if (profile == null || profile.isKids || needsPicker || !routeAdmitted || effectiveMetaId.isBlank()) return null
            if (owner.profileId != profile.id || sourceProfileId != profile.id) return null
            return RandomEpisodeAccess(owner, profile, effectiveMetaId, selection, sources)
        }
    }
}

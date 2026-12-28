package com.vortx.android.ui.randompick

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.MediaType
import com.vortx.android.profile.UserProfile

/** Quick Watch is consumed only by the exact detail route opened by the gesture. */
internal class QuickWatchRequest(
    private val type: MediaType,
    private val id: String,
    private val generation: Long,
    val providerGesture: () -> Boolean,
) {
    fun matches(currentType: MediaType, currentId: String, currentGeneration: Long): Boolean =
        type == currentType && id == currentId && generation == currentGeneration
}

/** One in-memory Library Play intent. A consumed intent still fences its unresolved source result. */
internal data class RandomTitlePlayRequest(
    val type: MediaType,
    val id: String,
    val owner: ContinueWatchingOwner,
    val profile: UserProfile,
    val detailGeneration: Long,
    val consumed: Boolean = false,
    val randomPlay: Boolean = false,
    val providerGesture: (() -> Boolean)? = null,
    val mixLaunch: com.vortx.android.ui.library.SeriesMixLaunch? = null,
) {
    fun isCurrent(
        currentOwner: ContinueWatchingOwner,
        currentProfile: UserProfile?,
        needsPicker: Boolean,
        currentType: MediaType?,
        currentId: String?,
        currentDetailGeneration: Long,
    ): Boolean = !needsPicker && currentProfile != null &&
        profile == currentProfile && owner.profileId == profile.id && owner == currentOwner &&
        id.isNotBlank() && (type == MediaType.MOVIE || type == MediaType.SERIES) &&
        type == currentType && id == currentId && detailGeneration == currentDetailGeneration

    /** A manual choice can retire automatic play while the previous composition is still observing rows. */
    fun canConsume(live: RandomTitlePlayRequest?): Boolean =
        !consumed && live?.consumed == false && sameIntent(live)

    /** Consumption is a one-shot UI flag, not a new route authority. Clearing the intent is revocation. */
    fun sameIntent(other: RandomTitlePlayRequest?): Boolean = other != null &&
        copy(consumed = false) == other.copy(consumed = false)
}

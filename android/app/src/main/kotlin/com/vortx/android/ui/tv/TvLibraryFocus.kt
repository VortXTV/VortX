package com.vortx.android.ui.tv

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.MetaItem
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.library.FinishWithin
import com.vortx.android.ui.library.LibraryGenrePolicy
import com.vortx.android.ui.library.LibrarySegment
import com.vortx.android.ui.library.LibrarySmartFilter

/** Session-local return address. Match type + id before consulting the original row order. */
internal class TvLibraryFocus(
    val owner: ContinueWatchingOwner,
    private val keys: List<String>,
    private val selected: String,
    val offset: Int,
    val genre: LibraryGenrePolicy.Choice = LibraryGenrePolicy.Choice.All,
    val segment: LibrarySegment = LibrarySegment.ALL,
    val filters: Set<LibrarySmartFilter> = emptySet(),
    val finish: FinishWithin = FinishWithin.OFF,
) {
    private val epoch = PlaybackOwnerEpoch.capture()
    private val viewer = access()
    private fun access(): Any? {
        val store = ProfileStore.sharedOrNull() ?: return null
        return store.pickerRoster.value?.comparisonAccess(store.profiles, store.active, store.needsPicker, owner.profileId)
    }

    fun current() = epoch != null && PlaybackOwnerEpoch.isCurrent(epoch) && viewer != null && access() === viewer

    fun rebind(card: MetaItem, expected: ContinueWatchingOwner?, rows: List<MetaItem>): MetaItem? =
        if (expected != owner) null else rows.singleOrNull { it.type == card.type && it.id == card.id }?.takeIf { it == card }

    fun target(expected: ContinueWatchingOwner?, shown: List<String>): String? {
        if (expected != owner) return null
        val index = keys.indexOf(selected)
        if (index < 0) return null
        val visible = shown.toHashSet()
        for (distance in keys.indices) {
            keys.getOrNull(index + distance)?.takeIf(visible::contains)?.let { return it }
            keys.getOrNull(index - distance)?.takeIf(visible::contains)?.let { return it }
        }
        return null
    }
}

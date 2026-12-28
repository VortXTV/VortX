package com.vortx.android.iptv

import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.data.CatalogRepository
import com.vortx.android.home.HomeLayout
import java.lang.ref.WeakReference
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow

/** The existing Live screen owns loading. A statistics visit cannot create a guide, start a
 * provider read or use the smaller search projection as an inventory. */
internal object LiveViewingDirectory {
    private val latest = MutableStateFlow(WeakReference<LiveViewModel>(null))
    val guides = latest.asStateFlow()

    fun observe(guide: LiveViewModel) {
        if (!guide.searchProjection) latest.value = WeakReference(guide)
    }

    fun clear(guide: LiveViewModel) {
        val current = latest.value
        if (current.get() === guide) latest.compareAndSet(current, WeakReference(null))
    }

    fun existing(repository: CatalogRepository) = latest.value.get()?.takeIf { it.ownsGuide(repository) }
}

/** The index already enforces visible group membership and unambiguous installation identity.
 * Recheck the publishing viewer and installation before returning even an aggregate. */
internal class LiveViewingStations(
    private val snapshot: AddonManagementSnapshot, index: LiveBackupIndex, private val current: () -> Boolean,
) {
    private val stations: Map<String, LiveBackupChoice>

    init {
        val allowed = snapshot.addons.filter(LiveRecordRights::viewingInstallation).mapTo(mutableSetOf()) { it.transportUrl }
        stations = index.choices.filter {
            val channel = it.listing.channel
            channel.addonBase in allowed && !channel.guideIdentityDisputed && HomeLayout.validLabel(channel.name)
        }.associateBy { it.listing.channel.hudIdentity() }
    }

    fun valid() = current() && snapshot.publishIfCurrent {} && current()

    fun choices() = if (valid()) stations else emptyMap()
}

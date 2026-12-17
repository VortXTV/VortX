package com.vortx.android.usenet

import com.vortx.android.config.RemoteConfig
import com.vortx.android.debrid.DebridOwnerScope
import com.vortx.android.debrid.DebridOwnerToken
import com.vortx.android.downloads.ServerDownloads
import com.vortx.android.engine.VortxServer
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sync.SessionOwnerSnapshot
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow

/** Process-only permission to show the option. Each download still needs a fresh foreground confirmation. */
internal object RepairOptIn {
    const val FLAG = "usenetDownloadRepair"
    const val PROTECTED_NOTE = "Download repair is unavailable while protected playback is active. " +
        "Reopen the app without saved server limits to use repair with unmetered servers."
    class Grant(
        val account: DebridOwnerToken, val epoch: PlaybackOwnerToken, val viewer: String,
        val recoveryVersion: Long = 1L,
    )

    val local = Session { eligible(it.account, it.epoch, it.viewer) }

    fun offers(source: StreamSource) =
        source.isUsenet && !source.isTorrent && !source.communityJsTransport &&
            source.sourceInstallation?.usenetRouteSlot != null && source.usenetServers.isEmpty() &&
            source.usenetUrls.singleOrNull()?.startsWith("https://") == true &&
            !ServerDownloads.requiresConsent(source)

    fun enabled(config: RemoteConfig.Snapshot) =
        config.isFeatureOn("protectedUsenetControl", true) && config.isFeatureOn("verifiedArchiveRepair", true) &&
            config.isFeatureOn(FLAG, true)

    fun eligible(account: DebridOwnerToken?, epoch: PlaybackOwnerToken?, viewer: String?): Boolean =
        !VortxServer.protectedTrial && enabled(RemoteConfig.current()) && viewerCurrent(account, epoch, viewer)

    fun viewerCurrent(account: DebridOwnerToken?, epoch: PlaybackOwnerToken?, viewer: String?): Boolean {
        if (account == null || epoch == null || viewer == null || !PlaybackOwnerEpoch.isCurrent(epoch)) return false
        val id = (account.scope as? DebridOwnerScope.Account)?.id ?: return false
        val roster = ProfileStore.sharedOrNull()?.pickerRoster?.value ?: return false
        return roster.account == SessionOwnerSnapshot.Account(id, account.generation) &&
            ServerDownloads.viewer() == viewer && PlaybackOwnerEpoch.isCurrent(epoch)
    }

    class Session(private val accepts: (Grant) -> Boolean) {
        private val chosen = MutableStateFlow<Grant?>(null)
        val state = chosen.asStateFlow()

        fun current(grant: Grant?): Boolean = grant != null && chosen.value === grant &&
            accepts(grant) && chosen.value === grant

        // Revocation during an asynchronous capability check must invalidate even a null-to-null transition.
        @Volatile private var version = Any()
        fun revision() = version

        fun change(previous: Grant?, next: Grant?, expected: Any = revision()) {
            if (next != null && !accepts(next)) return
            synchronized(this) {
                if (expected !== version || !chosen.compareAndSet(previous, next)) return
                version = Any()
            }
            if (next != null && !current(next)) chosen.compareAndSet(next, null)
        }

        fun revoke() = synchronized(this) {
            version = Any()
            chosen.value = null
        }
    }
}

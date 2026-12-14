package com.vortx.android.party

import android.content.pm.PackageManager
import android.content.res.Configuration
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.BuildConfig
import com.vortx.android.VortXApplication
import com.vortx.android.config.RemoteConfig
import com.vortx.android.data.CatalogRepository
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.StreamSource
import com.vortx.android.player.findActivity
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sync.VortXSyncManager
import java.util.UUID

/** PIN re-selection, profile switches and Kids profiles must revoke even a pending party. */
internal fun partyProfileLifetime(account: String, profile: String): Any? {
    val store = ProfileStore.sharedOrNull() ?: return null
    val roster = store.pickerRoster.value ?: return null
    val active = store.active ?: return null
    if (active.isKids || active.id != profile || roster.activeID != active.id ||
        roster.account.id != account || roster.profiles !== store.profiles ||
        roster.needsSelection || store.needsPicker) return null
    return store.preparedPlaybackAccess
}

/** An in-memory foreground room. The shell owns the session, never the route or decoder. */
class WatchPartyRoom internal constructor(
    internal val session: WatchPartyClientSession,
    internal val search: WatchPartySearch,
    internal val television: Boolean = false,
    internal val nicknames: WatchPartyNicknameStore? = null,
    internal val eligible: () -> Boolean,
) {
    internal var showing by mutableStateOf(false)
    // A local dismissal belongs to this consent ticket, even when the next episode replaces the player.
    internal var hiddenChatTicket by mutableStateOf<Any?>(null)
    internal var playerMetadata: MetaDetail? = null
    internal var pending by mutableStateOf<PartyRecommendation?>(null)
    internal var opened by mutableStateOf<Any?>(null)
    internal var attempted by mutableStateOf<Any?>(null)
    internal var manualEntry by mutableStateOf<Any?>(null)

    internal fun open() {
        if (eligible()) showing = true
    }

    internal fun current(request: PartyRecommendation): Boolean =
        eligible() && session.activeRoom() && session.state.value.followingHost &&
            search.choice.value === request && session.presence.value.localTarget() == request.target

    internal fun openTarget(request: PartyRecommendation, manual: Boolean): Boolean {
        if (!current(request)) return false
        if (manual && !search.manual(request.visit)) return false
        pending = search.choice.value
        showing = false
        return true
    }

    internal fun markManual(video: String?) {
        if (video != null && search.manualFor(video)) {
            opened = null
            pending = null
            manualEntry = null
        }
    }

    internal fun disconnect() {
        showing = false
        pending = null
        opened = null
        attempted = null
        manualEntry = null
        playerMetadata = null
        session.close()
    }

    internal fun playbackSelection(context: com.vortx.android.model.PlaybackContext?, source: StreamSource?) =
        partyPlaybackCard(playerMetadata, context, source)
}

@Composable
internal fun rememberWatchPartyRoom(
    manager: VortXSyncManager?, repo: CatalogRepository, television: Boolean,
    detail: MetaItem?, playing: Boolean, metadata: MetaDetail?, sourceEpoch: String,
    onOpenLocal: (MetaItem) -> Unit,
): WatchPartyRoom? {
    val context = LocalContext.current
    val app = context.applicationContext as? VortXApplication ?: return null
    val activity = context.findActivity() ?: return null
    val owner = LocalLifecycleOwner.current
    val scope = rememberCoroutineScope()
    if (manager == null || repo !is NativeCatalogRepository ||
        !WatchPartyBeta.allowed(BuildConfig.VERSION_NAME, BuildConfig.VERSION_CODE, RemoteConfig::isFeatureOn)) return null
    val visibility = app.watchPartyVisibility
    val access = visibility.access ?: return null
    val auth = manager.captureWatchPartyAuth() ?: return null
    val lifetime = partyProfileLifetime(auth.accountId, auth.profileId) ?: return null
    val room = remember(access, manager, repo, owner, activity, lifetime, auth.ownerEpoch, auth.accountId, auth.profileId, television) {
        val viewer = WatchPartyOwnerStamp(UUID.randomUUID().toString(), 0L, 0L, WatchPartyWire.LOBBY,
            auth.accountId, auth.profileId, auth.ownerEpoch, lifetime)
        val tv = television || (context.resources.configuration.uiMode and Configuration.UI_MODE_TYPE_MASK) ==
            Configuration.UI_MODE_TYPE_TELEVISION || context.packageManager.hasSystemFeature(PackageManager.FEATURE_LEANBACK)
        fun eligible() = visibility.access === access && owner.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED) &&
            WatchPartyBeta.allowed(BuildConfig.VERSION_NAME, BuildConfig.VERSION_CODE, RemoteConfig::isFeatureOn) &&
            partyProfileLifetime(viewer.accountId, viewer.profileId) === lifetime &&
            manager.captureWatchPartyAuth()?.let {
                it.accountId == viewer.accountId && it.profileId == viewer.profileId && it.ownerEpoch == viewer.ownerEpoch
            } == true
        val search = WatchPartySearch(scope, repo::partySourceHints)
        val session = WatchPartyClientSession(
            authAuthority = ManagerWatchPartyAuthAuthority(manager),
            currentOwner = { viewer.takeIf { eligible() } },
            hosts = app.watchPartyHosts,
            // The lobby only uses a mounted player's one-shot consumer.
            apply = { _, _, _ -> false },
            search = search,
            chatAccess = { original ->
                if (viewer != original || !eligible() || !owner.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) ||
                    activity.isInPictureInPictureMode) null
                else WatchPartyChat.Access(if (tv) WatchPartyChat.Device.TV else WatchPartyChat.Device.PHONE, lifetime)
            },
        )
        val nicknames = if (tv) null else WatchPartyNicknameStore(viewer, { app.noBackupFilesDir })
        WatchPartyRoom(session, search, tv, nicknames, ::eligible)
    }
    val session = room.session
    DisposableEffect(room, owner) {
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_RESUME -> session.observeGuest()
                Lifecycle.Event.ON_PAUSE -> {
                    room.showing = false
                    room.pending = null
                    room.opened = null
                    session.cancelConnecting()
                    session.pauseChat()
                    session.pauseGuestLookup()
                }
                Lifecycle.Event.ON_STOP -> session.ownerChanged()
                else -> Unit
            }
        }
        val disconnect = visibility.bind(access, room::disconnect)
        owner.lifecycle.addObserver(observer)
        onDispose {
            owner.lifecycle.removeObserver(observer)
            disconnect()
        }
    }
    androidx.compose.runtime.SideEffect { room.playerMetadata = metadata.takeIf { playing } }
    LaunchedEffect(room, sourceEpoch) {
        session.pauseGuestLookup()
        session.observeGuest()
    }
    val presence by session.presence.collectAsStateWithLifecycle()
    LaunchedEffect(room, playing, detail?.id) {
        if (playing) {
            room.opened = null
            room.manualEntry = null
        }
        if (!playing && presence.stage == PartyStage.SELECTING && presence.selection?.id != detail?.id) session.browse()
    }
    val pending = room.pending
    LaunchedEffect(room, pending, playing) {
        if (pending == null || playing) return@LaunchedEffect
        room.pending = null
        val latest = room.search.choice.value
        if (latest != null && latest.visit === pending.visit && latest.manual == pending.manual && room.current(latest)) {
            room.opened = pending.autoScope.takeUnless { pending.manual }
            room.manualEntry = pending.visit.takeIf { pending.manual }
            onOpenLocal(pending.target.item())
        }
    }
    if (room.showing && !playing && room.eligible()) {
        WatchPartyPanel(session, "", room = room) { room.showing = false }
    }
    return room
}
